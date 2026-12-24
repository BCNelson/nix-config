# Installs fam, the family cluster's command-line tool, for this Windows user.
#
#   irm @SERVER@/install.ps1 | iex
#
# It asks where you want to use fam:
#
#   Windows  fam.exe goes in %LOCALAPPDATA%\Programs\fam, added to your PATH.
#            No administrator rights needed.
#   WSL      fam goes inside your WSL Linux (the same install as on a Linux
#            computer). If WSL isn't set up yet, it sets it up first: that
#            needs an administrator prompt, and often a restart, after which
#            you run this again.
#
# Run it again any time to update fam. $env:FAM_INSTALL_MODE = 'windows' or
# 'wsl' skips the question.
& {
    $ErrorActionPreference = 'Stop'
    # Windows PowerShell 5.1 downloads very slowly while drawing progress.
    $ProgressPreference = 'SilentlyContinue'
    # ...and may not offer TLS 1.2 unless asked.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $server = '@SERVER@'
    $again = "irm $server/install.ps1 | iex"

    function Say([string]$text, [string]$color) {
        if ($color) { Write-Host $text -ForegroundColor $color } else { Write-Host $text }
    }

    # wsl.exe, quietly, returning its exit code. (With 'Stop' in force,
    # Windows PowerShell 5.1 turns anything a program prints on stderr into
    # an error, so this runs with 'Continue'.)
    function Wsl-Quiet([string[]]$wslArgs) {
        $ErrorActionPreference = 'Continue'
        & wsl.exe @wslArgs *> $null
        return $LASTEXITCODE
    }

    # ready: a default WSL Linux that runs and has curl. nocurl: it runs but
    # can't download. none: no working WSL Linux (or no WSL at all).
    function Wsl-State {
        if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { return 'none' }
        if ((Wsl-Quiet @('-e', 'sh', '-c', 'command -v curl')) -eq 0) { return 'ready' }
        if ((Wsl-Quiet @('-e', 'true')) -eq 0) { return 'nocurl' }
        return 'none'
    }

    function Install-Windows {
        # A 32-bit PowerShell on 64-bit Windows reports x86 here; the real
        # CPU is in PROCESSOR_ARCHITEW6432.
        $cpu = $env:PROCESSOR_ARCHITEW6432
        if (-not $cpu) { $cpu = $env:PROCESSOR_ARCHITECTURE }
        switch ($cpu) {
            'AMD64' { $arch = 'amd64' }
            'ARM64' { $arch = 'arm64' }
            default { throw "fam doesn't have a build for this computer's CPU ($cpu)." }
        }

        $dir = $env:FAM_INSTALL_DIR
        if (-not $dir) { $dir = Join-Path $env:LOCALAPPDATA 'Programs\fam' }
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $exe = Join-Path $dir 'fam.exe'
        $tmp = "$exe.download"

        Say "Downloading fam for Windows ($arch)..."
        Invoke-WebRequest -UseBasicParsing -Uri "$server/download/fam-windows-$arch.exe" -OutFile $tmp
        try {
            Move-Item -Force -Path $tmp -Destination $exe
        } catch {
            Remove-Item -Force -ErrorAction SilentlyContinue $tmp
            throw "Couldn't replace $exe. Is fam running in another window? Close it and try again."
        }

        # Add the folder to this user's PATH, for new terminals...
        $added = $false
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $parts = @(($userPath -split ';') | Where-Object { $_ })
        if ($parts -notcontains $dir) {
            [Environment]::SetEnvironmentVariable('Path', (($parts + $dir) -join ';'), 'User')
            $added = $true
        }
        # ...and for this one.
        if ((($env:Path -split ';') | Where-Object { $_ }) -notcontains $dir) { $env:Path = "$env:Path;$dir" }

        Say "Installed $exe"
        # ($IsWindows is unset in Windows PowerShell 5.1, which only runs on
        # Windows.)
        if ($IsWindows -ne $false) { & $exe version }

        if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
            Say ''
            Say 'fam needs git too. Install it with:' Yellow
            Say '    winget install --id Git.Git -e' Yellow
            Say '(or from https://git-scm.com/downloads/win), then open a new terminal.' Yellow
        }
        Say ''
        Say 'Next: fam login'
        if ($added) { Say '(Terminals that were already open need reopening before they find fam.)' }
    }

    function Install-InWsl {
        Say 'Installing fam inside WSL...'
        $ErrorActionPreference = 'Continue'
        & wsl.exe -e sh -c "curl -fsSL '$server/install.sh' | sh"
        if ($LASTEXITCODE -ne 0) { throw "Installing fam inside WSL failed (see above)." }
        Say ''
        Say 'Next: open your WSL Linux (type wsl, or open Ubuntu from the Start menu) and run:'
        Say '    fam login'
        Say 'Use fam, git and your coding agent from there. Your files live in Linux (~), which'
        Say 'Windows apps can open as \\wsl$ in File Explorer.'
    }

    function Setup-Wsl {
        Say ''
        Say "WSL isn't set up on this computer yet. Setting it up:" Cyan
        Say '  - asks for administrator permission (Windows shows a prompt),'
        Say '  - downloads Ubuntu, a few hundred MB,'
        Say '  - often needs a restart, and asks you to pick a Linux username and password.'
        $answer = Read-Host 'Set it up now? [Y/n]'
        if ("$answer".Trim() -match '^[nN]') {
            Say "Nothing changed. To use fam in Windows instead, run this again and choose 1."
            return
        }
        try {
            Start-Process -FilePath 'wsl.exe' -ArgumentList '--install', '--distribution', 'Ubuntu' -Verb RunAs -Wait
        } catch {
            throw "WSL wasn't set up: Windows didn't get administrator permission. Run this again to retry, or choose Windows instead."
        }
        # Sometimes it's ready straight away (WSL was half there, and Ubuntu
        # asked for a username in its own window).
        if ((Wsl-State) -eq 'ready') {
            Install-InWsl
            return
        }
        Say ''
        Say 'WSL is set up, but not finished. Next:' Cyan
        Say '  1. Restart Windows if it asked you to.'
        Say '  2. Open "Ubuntu" from the Start menu, and choose a username and password when it asks.'
        Say '     (They are only for Linux on this computer.)'
        Say '  3. Run this again and choose WSL:'
        Say "         $again"
    }

    $mode = "$env:FAM_INSTALL_MODE".Trim().ToLower()
    if (-not $mode) {
        Say 'Where will you use fam?'
        Say '  1) Windows: in PowerShell or Windows Terminal. The simplest choice.'
        Say '  2) WSL: in Linux, running inside Windows. Some coding agents work best there.'
        Say '     The first time, it needs a few minutes of setup and maybe a restart.'
        $answer = Read-Host 'Choose 1 or 2 [1]'
        if ("$answer".Trim() -match '^(2|w)') { $mode = 'wsl' } else { $mode = 'windows' }
    }

    switch ($mode) {
        'windows' { Install-Windows }
        'native' { Install-Windows }
        'wsl' {
            switch (Wsl-State) {
                'ready' { Install-InWsl }
                'nocurl' {
                    throw "Your WSL Linux has no curl to download fam with. Open it, install curl (on Ubuntu: sudo apt install curl), and run this again."
                }
                default { Setup-Wsl }
            }
        }
        default { throw "FAM_INSTALL_MODE should be windows or wsl, not '$mode'." }
    }
}
