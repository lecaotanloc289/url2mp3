# url2mp3 installer for Windows: the app, the command-line tool, or both.
#
#   irm https://raw.githubusercontent.com/lecaotanloc289/url2mp3/master/install.ps1 | iex
#
# With options (here: the CLI only):
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/lecaotanloc289/url2mp3/master/install.ps1))) -Cli
#
# Without -App / -Cli / -All it asks. The CLI also gets what it needs on PATH: yt-dlp (replaced if
# too old for YouTube), deno and ffmpeg, downloaded into the same folder. Every download is
# checked against its publisher's SHA-256 list. macOS and Linux: install.sh.
#
# Works in Windows PowerShell 5.1 and PowerShell 7. Everything runs inside Install-Url2mp3, so
# `irm | iex` leaves no variables or preferences behind in the caller's session, and errors end
# the function rather than closing the window.
param(
    [switch]$App,
    [switch]$Cli,
    [switch]$All,
    [string]$Version = $env:URL2MP3_VERSION,
    [string]$BinDir = $env:URL2MP3_BIN_DIR,
    [switch]$NoDeps,
    [switch]$NoModifyPath,
    [switch]$Help
)

function Install-Url2mp3 {
    param($App, $Cli, $All, $Version, $BinDir, $NoDeps, $NoModifyPath, $Help)

    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue' # Invoke-WebRequest's progress bar makes 5.1 crawl
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072 # TLS 1.2

    $Repo = 'lecaotanloc289/url2mp3'
    $UseVi = switch -Wildcard ($env:URL2MP3_LANG) {
        'vi*' { $true }
        'en*' { $false }
        default { (Get-UICulture).TwoLetterISOLanguageName -eq 'vi' -or (Get-Culture).TwoLetterISOLanguageName -eq 'vi' }
    }
    # A saved copy run by Windows PowerShell 5.1 is read as ANSI, which garbles Vietnamese (one
    # character here becomes two): then English. Vietnamese text sits in double quotes only, where
    # the curly quotes that garbling can produce don't end the string.
    if ("đ".Length -ne 1) { $UseVi = $false }

    function T([string]$vi, [string]$en) { if ($UseVi) { $vi } else { $en } }
    function Info([string]$vi, [string]$en) { Write-Host '==> ' -ForegroundColor Blue -NoNewline; Write-Host (T $vi $en) }
    function Ok([string]$vi, [string]$en) { Write-Host ' v  ' -ForegroundColor Green -NoNewline; Write-Host (T $vi $en) }
    function Warn([string]$vi, [string]$en) { Write-Host ' !  ' -ForegroundColor Yellow -NoNewline; Write-Host (T $vi $en) }
    function Fail([string]$vi, [string]$en) { throw (T $vi $en) }

    if ($Help) {
        @'
url2mp3 installer (Windows)

  install.ps1 [-App | -Cli | -All] [options]

  -App            the app (installs for the current user, no admin needed)
  -Cli            the url2mp3 terminal command, with yt-dlp, deno and ffmpeg
  -All            both
  -Version X.Y.Z  a given release instead of the latest
  -BinDir DIR     where the CLI and its tools go (default %LOCALAPPDATA%\url2mp3-cli)
  -NoDeps         don't install yt-dlp, deno or ffmpeg
  -NoModifyPath   don't add the folder to the user PATH

Environment: URL2MP3_INSTALL=app|cli|all (for `irm | iex`), URL2MP3_VERSION, URL2MP3_BIN_DIR,
URL2MP3_LANG=vi|en.
'@ | Write-Host
        return
    }

    # --- Downloads and checksums -------------------------------------------------------------

    $Tmp = Join-Path ([IO.Path]::GetTempPath()) ("url2mp3-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $Tmp | Out-Null

    function Get-Download([string]$Url, [string]$Out) {
        Invoke-WebRequest -Uri $Url -OutFile $Out -UseBasicParsing
    }

    # The SHA-256 a sums file gives NAME, or with -Single the only hash in a file that holds one
    # (deno's .sha256sum is Get-FileHash output).
    function Find-Hash([string]$SumsFile, [string]$Name, [switch]$Single) {
        foreach ($line in Get-Content -LiteralPath $SumsFile) {
            if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$' -and $Matches[2] -eq $Name) {
                return $Matches[1].ToLower()
            }
        }
        if ($Single) {
            $all = [regex]::Matches((Get-Content -LiteralPath $SumsFile -Raw), '\b[0-9a-fA-F]{64}\b')
            if ($all.Count -eq 1) { return $all[0].Value.ToLower() }
        }
        return $null
    }

    function Test-Hash([string]$File, [string]$Want) {
        (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLower() -eq $Want
    }

    function Assert-Hash([string]$File, [string]$Name, [string]$SumsFile, [switch]$Single) {
        $want = Find-Hash $SumsFile $Name -Single:$Single
        if (-not $want -or -not (Test-Hash $File $want)) {
            Fail "${Name}: checksum không khớp, đã dừng" "${Name}: checksum mismatch, stopping"
        }
    }

    # One of url2mp3's own release files, checked against the SHA-256 GitHub recorded when it was
    # uploaded (the release API's "digest"), else the release's SHA256SUMS, which can lag behind
    # a file uploaded again. Neither there: HTTPS alone vouches for it.
    $digests = @{}
    function Assert-Own([string]$File, [string]$Name) {
        $want = $digests[$Name]
        if (-not $want -and (Test-Path -LiteralPath "$Tmp\SHA256SUMS")) { $want = Find-Hash "$Tmp\SHA256SUMS" $Name }
        if (-not $want) {
            Warn "Không có checksum cho $Name, chỉ dựa vào HTTPS" "No checksum for ${Name}: trusting HTTPS alone"
        } elseif (-not (Test-Hash $File $want)) {
            Fail "${Name}: checksum không khớp, đã dừng" "${Name}: checksum mismatch, stopping"
        }
    }

    # Extracts the entries with these file names, wherever they sit in the zip, into DIR.
    function Expand-Named([string]$Zip, [string[]]$Names, [string]$Dir) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        New-Item -ItemType Directory -Force -Path $Dir | Out-Null
        $z = [IO.Compression.ZipFile]::OpenRead($Zip)
        try {
            foreach ($e in $z.Entries) {
                if ($Names -contains $e.Name) {
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($e, (Join-Path $Dir $e.Name), $true)
                }
            }
        } finally { $z.Dispose() }
        foreach ($n in $Names) {
            if (-not (Test-Path -LiteralPath (Join-Path $Dir $n))) { Fail "Không thấy $n trong $Zip" "No $n in $Zip" }
        }
    }

    # Into the bin dir. Windows won't overwrite a running .exe but lets it be renamed, so the old
    # one moves aside first.
    $state = @{ Put = $false; App = $null }
    function Install-Exe([string]$Src, [string]$Name) {
        $dest = Join-Path $BinDir $Name
        $old = "$dest.old"
        if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $dest) { Move-Item -LiteralPath $dest -Destination $old -Force }
        Copy-Item -LiteralPath $Src -Destination $dest
        if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
        $state.Put = $true
    }

    function Find-Command([string]$Name) {
        $c = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c) { $c.Source } else { $null }
    }

    try {
        # --- What to install -------------------------------------------------------------------

        $what = if ($All) { 'all' } elseif ($App -and $Cli) { 'all' } elseif ($App) { 'app' } elseif ($Cli) { 'cli' } else { $env:URL2MP3_INSTALL }
        if ($what -and @('app', 'cli', 'all') -notcontains $what) {
            Fail "URL2MP3_INSTALL phải là app, cli hoặc all" "URL2MP3_INSTALL must be app, cli or all"
        }
        if (-not $what) {
            $nonInteractive = [Environment]::GetCommandLineArgs() | Where-Object { $_ -like '-NonI*' }
            if ([Environment]::UserInteractive -and -not $nonInteractive) {
                Write-Host (T "Cài gì?" 'What should be installed?')
                Write-Host (T "  1) App url2mp3 (cửa sổ; đã kèm sẵn ffmpeg, tự tải yt-dlp)" '  1) The url2mp3 app (a window; ships ffmpeg, fetches yt-dlp itself)')
                Write-Host (T "  2) Lệnh terminal url2mp3 (CLI), kèm yt-dlp, deno, ffmpeg" '  2) The url2mp3 terminal command (CLI), with yt-dlp, deno, ffmpeg')
                Write-Host (T "  3) Cả hai" '  3) Both')
                $ans = Read-Host (T "Chọn [1]" 'Choice [1]')
                $what = switch ($ans.Trim()) {
                    '' { 'app' } '1' { 'app' } '2' { 'cli' } '3' { 'all' }
                    default { Fail "Lựa chọn không hợp lệ: $ans" "Not a choice: $ans" }
                }
            } else {
                $what = 'cli'
                Info "Không có terminal để hỏi: cài CLI (dùng -App hoặc -All để cài app)." `
                    'No terminal to ask on: installing the CLI (pass -App or -All for the app).'
            }
        }
        if (-not $BinDir) { $BinDir = Join-Path $env:LOCALAPPDATA 'url2mp3-cli' }
        $BinDir = [IO.Path]::GetFullPath($BinDir)

        # --- Release ---------------------------------------------------------------------------

        $api = "https://api.github.com/repos/$Repo/releases"
        $rel = $null
        if (-not $Version) {
            $rel = Invoke-RestMethod -Uri "$api/latest" -UseBasicParsing
            $Version = $rel.tag_name
        } else {
            try { $rel = Invoke-RestMethod -Uri "$api/tags/v$($Version.TrimStart('v'))" -UseBasicParsing } catch { }
        }
        if ($rel) {
            foreach ($a in $rel.assets) {
                if ($a.digest -like 'sha256:*') { $digests[$a.name] = $a.digest.Substring(7).ToLower() }
            }
        }
        $Version = $Version.TrimStart('v')
        $tag = "v$Version"
        $base = "https://github.com/$Repo/releases/download/$tag"
        Info "url2mp3 $Version (Windows)" "url2mp3 $Version (Windows)"
        try { Get-Download "$base/SHA256SUMS" "$Tmp\SHA256SUMS" } catch { }

        # --- The app ---------------------------------------------------------------------------

        if ($what -ne 'cli') {
            $name = "url2mp3_${Version}_x64-setup.exe"
            Info "Tải $name" "Downloading $name"
            Get-Download "$base/$name" "$Tmp\$name"
            Assert-Own "$Tmp\$name" $name
            Info "Cài app (cho người dùng hiện tại, không cần quyền admin)..." 'Installing the app (for the current user, no admin needed)...'
            # NSIS silent install; the installer closes a running url2mp3 itself.
            $p = Start-Process -FilePath "$Tmp\$name" -ArgumentList '/S' -Wait -PassThru
            if ($p.ExitCode -ne 0) { Fail "Bộ cài app lỗi (mã $($p.ExitCode))" "The app installer failed (code $($p.ExitCode))" }
            $exe = Join-Path $env:LOCALAPPDATA 'url2mp3\url2mp3.exe'
            $state.App = $true
            if (Test-Path -LiteralPath $exe) { Ok "App: $exe" "App: $exe" } else { Ok "Đã cài app" 'App installed' }
        }

        # --- The CLI ---------------------------------------------------------------------------

        if ($what -ne 'app') {
            New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
            $asset = 'url2mp3-cli-x86_64-pc-windows-msvc.zip'
            Info "Tải $asset" "Downloading $asset"
            Get-Download "$base/$asset" "$Tmp\$asset"
            Assert-Own "$Tmp\$asset" $asset
            Expand-Named "$Tmp\$asset" @('url2mp3.exe') "$Tmp\cli"
            Install-Exe "$Tmp\cli\url2mp3.exe" 'url2mp3.exe'
            Ok "$(& "$BinDir\url2mp3.exe" --version) -> $BinDir\url2mp3.exe" "$(& "$BinDir\url2mp3.exe" --version) -> $BinDir\url2mp3.exe"

            # What the user will have once the folder is first on PATH.
            $origPath = $env:Path
            $env:Path = "$BinDir;$env:Path"

            if (-not $NoDeps) {
                # yt-dlp. Versions are dates (2025.11.12); YouTube changes often enough that one
                # more than three months old usually fails.
                $have = Find-Command 'yt-dlp'
                $fresh = $false
                if ($have) {
                    # No 2>$null: in 5.1 with ErrorAction Stop, a redirected stderr line throws.
                    $v = try { & $have --version | Select-Object -First 1 } catch { '' }
                    if ($v -match '^(\d{4})\.(\d{1,2})\.') {
                        $age = ((Get-Date).Year * 12 + (Get-Date).Month) - ([int]$Matches[1] * 12 + [int]$Matches[2])
                        $fresh = $age -le 3
                    }
                    if ($fresh) { Ok "yt-dlp $v ($have)" "yt-dlp $v ($have)" }
                    else { Warn "yt-dlp $v ở $have quá cũ cho YouTube, cài bản mới" "yt-dlp $v at $have is too old for YouTube: installing a current one" }
                }
                if (-not $fresh) {
                    $ytBase = 'https://github.com/yt-dlp/yt-dlp/releases/latest/download'
                    Info "Tải yt-dlp.exe" 'Downloading yt-dlp.exe'
                    Get-Download "$ytBase/SHA2-256SUMS" "$Tmp\ytdlp.sums"
                    Get-Download "$ytBase/yt-dlp.exe" "$Tmp\yt-dlp.exe"
                    Assert-Hash "$Tmp\yt-dlp.exe" 'yt-dlp.exe' "$Tmp\ytdlp.sums"
                    Install-Exe "$Tmp\yt-dlp.exe" 'yt-dlp.exe'
                    Ok "yt-dlp $(& "$BinDir\yt-dlp.exe" --version) -> $BinDir\yt-dlp.exe" "yt-dlp $(& "$BinDir\yt-dlp.exe" --version) -> $BinDir\yt-dlp.exe"
                }

                # deno, yt-dlp's JavaScript runtime for YouTube's signature challenge.
                $have = Find-Command 'deno'
                if ($have) {
                    Ok "$(& $have --version | Select-Object -First 1) ($have)" "$(& $have --version | Select-Object -First 1) ($have)"
                } else {
                    $n = 'deno-x86_64-pc-windows-msvc.zip'
                    $denoBase = 'https://github.com/denoland/deno/releases/latest/download'
                    Info "Tải deno ($n)" "Downloading deno ($n)"
                    Get-Download "$denoBase/$n.sha256sum" "$Tmp\deno.sums"
                    Get-Download "$denoBase/$n" "$Tmp\$n"
                    Assert-Hash "$Tmp\$n" $n "$Tmp\deno.sums" -Single
                    Expand-Named "$Tmp\$n" @('deno.exe') "$Tmp\deno"
                    Install-Exe "$Tmp\deno\deno.exe" 'deno.exe'
                    Ok "$(& "$BinDir\deno.exe" --version | Select-Object -First 1) -> $BinDir\deno.exe" "$(& "$BinDir\deno.exe" --version | Select-Object -First 1) -> $BinDir\deno.exe"
                }

                # ffmpeg: gyan.dev's "essentials" build (lame, opus, aac), about 120 MB.
                $have = Find-Command 'ffmpeg'
                if ($have) {
                    Ok "ffmpeg ($have)" "ffmpeg ($have)"
                } else {
                    $n = 'ffmpeg-release-essentials.zip'
                    $ffBase = 'https://www.gyan.dev/ffmpeg/builds'
                    Info "Tải ffmpeg ($n, ~120 MB)" "Downloading ffmpeg ($n, ~120 MB)"
                    Get-Download "$ffBase/$n.sha256" "$Tmp\ffmpeg.sums"
                    Get-Download "$ffBase/$n" "$Tmp\$n"
                    Assert-Hash "$Tmp\$n" $n "$Tmp\ffmpeg.sums" -Single
                    Expand-Named "$Tmp\$n" @('ffmpeg.exe', 'ffprobe.exe') "$Tmp\ffmpeg"
                    Install-Exe "$Tmp\ffmpeg\ffmpeg.exe" 'ffmpeg.exe'
                    Install-Exe "$Tmp\ffmpeg\ffprobe.exe" 'ffprobe.exe'
                    Ok "ffmpeg -> $BinDir\ffmpeg.exe" "ffmpeg -> $BinDir\ffmpeg.exe"
                }
            }

            # --- PATH: first in the user's PATH, so it wins over an older yt-dlp elsewhere ------
            # Read and written raw, so entries like %USERPROFILE%\... stay unexpanded.
            $key = 'HKCU:\Environment'
            $raw = (Get-Item -Path $key).GetValue('Path', '', 'DoNotExpandEnvironmentNames')
            $parts = @($raw -split ';' | Where-Object { $_ })
            if ($parts -notcontains $BinDir) {
                if ($NoModifyPath) {
                    Warn "$BinDir chưa nằm trong PATH" "$BinDir isn't on PATH"
                } else {
                    New-ItemProperty -Path $key -Name Path -PropertyType ExpandString -Force `
                        -Value ((@($BinDir) + $parts) -join ';') | Out-Null
                    # Setting any variable through .NET broadcasts WM_SETTINGCHANGE, so terminals
                    # opened from now on see the new PATH.
                    [Environment]::SetEnvironmentVariable('URL2MP3_INSTALLER', '1', 'User')
                    [Environment]::SetEnvironmentVariable('URL2MP3_INSTALLER', $null, 'User')
                    Ok "Thêm $BinDir vào PATH của người dùng" "Added $BinDir to the user PATH"
                }
            }
            # The machine PATH comes before the user's: an old yt-dlp there would still win.
            $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';' | Where-Object { $_ }
            foreach ($d in $machine) {
                $y = Join-Path $d 'yt-dlp.exe'
                if ((Test-Path -LiteralPath "$BinDir\yt-dlp.exe") -and (Test-Path -LiteralPath $y)) {
                    Warn "$y nằm trong PATH hệ thống nên được dùng trước $BinDir\yt-dlp.exe: hãy gỡ nó hoặc cập nhật (yt-dlp -U)" `
                        "$y is on the system PATH, so it wins over $BinDir\yt-dlp.exe: remove or update it (yt-dlp -U)"
                    break
                }
            }
            # No duplicate entry in this session's PATH.
            if (($origPath -split ';') -contains $BinDir) { $env:Path = $origPath }
        }

        Write-Host ''
        Ok "Xong." 'Done.'
        if ($state.App) { Info "Mở app từ menu Start: url2mp3" 'Open the app from the Start menu: url2mp3' }
        if ($what -ne 'app') {
            Info "Thử (trong cửa sổ này hoặc terminal mới):" 'Try (in this window or a new terminal):'
            Write-Host '      url2mp3 "never gonna give you up"'
            Write-Host '      url2mp3 --help'
        }
    } catch {
        Write-Host ' x  ' -ForegroundColor Red -NoNewline
        Write-Host $_.Exception.Message
    } finally {
        Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Install-Url2mp3 -App $App -Cli $Cli -All $All -Version $Version -BinDir $BinDir `
    -NoDeps $NoDeps -NoModifyPath $NoModifyPath -Help $Help
