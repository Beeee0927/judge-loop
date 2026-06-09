[CmdletBinding()]
param(
    [Alias("repo-path", "repo")]
    [string]$RepoPath = (Get-Location).Path,

    [string]$Task,

    [Alias("n")]
    [string]$New,

    [switch]$Status,

    [switch]$Reset,

    [switch]$Force,

    [Alias("codex-session-id")]
    [string]$CodexSessionId,

    [Alias("reviewer-session-id")]
    [string]$ReviewerSessionId,

    [Alias("reviewer-model")]
    [string]$ReviewerModel,

    [Alias("reviewer-agent")]
    [string]$ReviewerAgent,

    [Alias("codex-executable")]
    [string]$CodexExecutable = "codex",

    [Alias("claude-executable")]
    [string]$ClaudeExecutable = "claude-ds",

    [ValidateSet("default", "acceptEdits", "auto", "bypassPermissions", "dontAsk", "plan")]
    [Alias("reviewer-permission-mode")]
    [string]$ReviewerPermissionMode = "dontAsk",

    [Alias("poll-seconds")]
    [int]$PollSeconds = 3,

    [Alias("max-rounds")]
    [int]$MaxRounds = 20,

    [Alias("require-git-repo")]
    [switch]$RequireGitRepo,

    [switch]$Once
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Step {
    param([string]$Message)
    $stamp = Get-Date -Format "HH:mm:ss"
    Write-Host "[$stamp] $Message"
}

function Set-JsonProperty {
    param(
        [Parameter(Mandatory = $true)] [object]$Object,
        [Parameter(Mandatory = $true)] [string]$Name,
        [object]$Value
    )

    if ($Object.PSObject.Properties.Name -contains $Name) {
        $Object.$Name = $Value
    } else {
        Add-Member -InputObject $Object -NotePropertyName $Name -NotePropertyValue $Value
    }
}

function Save-State {
    param(
        [Parameter(Mandatory = $true)] [object]$State,
        [Parameter(Mandatory = $true)] [string]$Path
    )

    Set-JsonProperty -Object $State -Name "updatedAt" -Value ((Get-Date).ToString("o"))
    $State | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Read-State {
    param([Parameter(Mandatory = $true)] [string]$Path)
    return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
}

function Resolve-RepoRelativePath {
    param(
        [Parameter(Mandatory = $true)] [string]$Root,
        [Parameter(Mandatory = $true)] [string]$RelativePath
    )

    if ([System.IO.Path]::IsPathRooted($RelativePath)) {
        throw "state.json path must be repo-relative: $RelativePath"
    }

    $full = [System.IO.Path]::GetFullPath((Join-Path $Root $RelativePath))
    $rootFull = [System.IO.Path]::GetFullPath($Root)

    if (-not $rootFull.EndsWith([System.IO.Path]::DirectorySeparatorChar)) {
        $rootFull = $rootFull + [System.IO.Path]::DirectorySeparatorChar
    }

    if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "state.json path escapes repo root: $RelativePath"
    }

    return $full
}

function New-InitialState {
    param(
        [Parameter(Mandatory = $true)] [string]$InitialTask,
        [Parameter(Mandatory = $true)] [string]$SessionId
    )

    return [pscustomobject]@{
        version = 1
        phase = "idle"
        round = 0
        task = $InitialTask
        handoff = $null
        review = $null
        reviewerSessionId = $SessionId
        reviewerSessionStarted = $false
        updatedAt = (Get-Date).ToString("o")
        lastError = $null
    }
}

function ConvertTo-PowerShellLiteral {
    param([AllowNull()] [object]$Value)

    if ($null -eq $Value) {
        return "''"
    }

    return "'" + ([string]$Value).Replace("'", "''") + "'"
}

function Invoke-AgentCommand {
    param(
        [Parameter(Mandatory = $true)] [string]$Root,
        [Parameter(Mandatory = $true)] [string]$Command,
        [Parameter(Mandatory = $true)] [string[]]$Arguments,
        [string]$StandardInput,
        [switch]$AppendStandardInputAsArgument,
        [Parameter(Mandatory = $true)] [string]$LogPath,
        [string]$StdoutPath,
        [string]$ConsoleOutputPath,
        [switch]$LoadProfile
    )

    $promptPath = $null
    if ($null -ne $StandardInput) {
        $promptPath = Join-Path ([System.IO.Path]::GetTempPath()) ("judge-loop-prompt-{0}.txt" -f ([guid]::NewGuid().ToString("N")))
        $utf8NoBom = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($promptPath, $StandardInput, $utf8NoBom)
    }

    $commandLiteral = ConvertTo-PowerShellLiteral $Command
    $argumentLiterals = @($Arguments | ForEach-Object { ConvertTo-PowerShellLiteral $_ })
    $argumentArray = "@(" + ($argumentLiterals -join ", ") + ")"
    $promptPathLiteral = ConvertTo-PowerShellLiteral $promptPath
    $appendInputAsArgumentLiteral = if ($AppendStandardInputAsArgument) { '$true' } else { '$false' }
    $profileLine = if ($LoadProfile) {
        'if (Test-Path -LiteralPath $PROFILE) { . $PROFILE }'
    } else {
        ''
    }

    $childScript = @"
`$ErrorActionPreference = 'Continue'
`$ProgressPreference = 'SilentlyContinue'
`$Error.Clear()
try {
    `$utf8 = New-Object System.Text.UTF8Encoding `$false
    [Console]::OutputEncoding = `$utf8
    `$OutputEncoding = `$utf8
} catch {
}
$profileLine
`$cmd = $commandLiteral
`$cmdArgs = $argumentArray
`$promptPath = $promptPathLiteral
if ([string]::IsNullOrWhiteSpace(`$promptPath)) {
    & `$cmd @cmdArgs
} elseif ($appendInputAsArgumentLiteral) {
    `$promptText = Get-Content -LiteralPath `$promptPath -Raw -Encoding UTF8
    & `$cmd @cmdArgs `$promptText
} else {
    Get-Content -LiteralPath `$promptPath -Raw -Encoding UTF8 | & `$cmd @cmdArgs
}
`$success = `$?
`$exitCode = `$global:LASTEXITCODE
if (`$null -ne `$exitCode) {
    exit `$exitCode
}
if (`$Error.Count -gt 0) {
    exit 1
}
if (-not `$success) {
    exit 1
}
exit 0
"@

    $encodedCommand = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($childScript))
    $powershellExe = Join-Path $PSHOME "powershell.exe"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $powershellExe
    $psi.Arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedCommand"
    $psi.WorkingDirectory = $Root
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $utf8Encoding = New-Object System.Text.UTF8Encoding $false
    if ($psi.PSObject.Properties.Name -contains "StandardOutputEncoding") {
        $psi.StandardOutputEncoding = $utf8Encoding
    }
    if ($psi.PSObject.Properties.Name -contains "StandardErrorEncoding") {
        $psi.StandardErrorEncoding = $utf8Encoding
    }

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi

    try {
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        $process.WaitForExit()
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        $exitCode = $process.ExitCode
    } finally {
        if (-not [string]::IsNullOrWhiteSpace($promptPath) -and (Test-Path -LiteralPath $promptPath)) {
            Remove-Item -LiteralPath $promptPath -Force
        }
    }

    $combined = @($stdout, $stderr) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Join-StringWithNewline

    if ($null -eq $combined) {
        $combined = ''
    }

    Set-Content -LiteralPath $LogPath -Value $combined -Encoding UTF8
    if (-not [string]::IsNullOrWhiteSpace($StdoutPath)) {
        Set-Content -LiteralPath $StdoutPath -Value $stdout -Encoding UTF8
    }

    $consoleOutput = $combined
    if (-not [string]::IsNullOrWhiteSpace($ConsoleOutputPath) -and (Test-Path -LiteralPath $ConsoleOutputPath)) {
        $consoleOutput = Get-Content -LiteralPath $ConsoleOutputPath -Raw -Encoding UTF8
    }

    if (-not [string]::IsNullOrWhiteSpace($consoleOutput)) {
        Write-Host $consoleOutput
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Stdout = $stdout
        Stderr = $stderr
        Combined = $combined
    }
}

function Join-StringWithNewline {
    begin {
        $items = New-Object System.Collections.Generic.List[string]
    }
    process {
        if ($null -ne $_) {
            $items.Add([string]$_)
        }
    }
    end {
        if ($items.Count -eq 0) {
            return $null
        }
        return [string]::Join([Environment]::NewLine, $items.ToArray())
    }
}

function Add-CodexOutputLastMessageArg {
    param(
        [Parameter(Mandatory = $true)] [string[]]$Arguments,
        [Parameter(Mandatory = $true)] [string]$LastMessagePath
    )

    $result = New-Object System.Collections.Generic.List[string]
    if ($Arguments.Count -gt 0 -and $Arguments[$Arguments.Count - 1] -eq "-") {
        for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) {
            $result.Add($Arguments[$i])
        }
        $result.Add("--output-last-message")
        $result.Add($LastMessagePath)
        $result.Add("-")
    } else {
        foreach ($arg in $Arguments) {
            $result.Add($arg)
        }
        $result.Add("--output-last-message")
        $result.Add($LastMessagePath)
    }

    return [string[]]$result.ToArray()
}

function Invoke-CodexTurn {
    param(
        [Parameter(Mandatory = $true)] [string]$Root,
        [Parameter(Mandatory = $true)] [string]$Prompt,
        [string]$SessionId,
        [Parameter(Mandatory = $true)] [string]$LogPath
    )

    $args = @()
    if ([string]::IsNullOrWhiteSpace($SessionId)) {
        $args = @("exec", "resume")
        if (-not $RequireGitRepo) {
            $args += "--skip-git-repo-check"
        }
        $args += @("--last", "-")
    } else {
        $args = @("exec", "resume")
        if (-not $RequireGitRepo) {
            $args += "--skip-git-repo-check"
        }
        $args += @($SessionId, "-")
    }

    $lastMessagePath = Join-Path ([System.IO.Path]::GetTempPath()) ("judge-loop-codex-last-{0}.md" -f ([guid]::NewGuid().ToString("N")))
    $codexArgs = Add-CodexOutputLastMessageArg -Arguments $args -LastMessagePath $lastMessagePath

    try {
        Write-Step "Codex: $($codexArgs -join ' ')"
        $result = Invoke-AgentCommand `
            -Root $Root `
            -Command $CodexExecutable `
            -Arguments $codexArgs `
            -StandardInput $Prompt `
            -LogPath $LogPath `
            -ConsoleOutputPath $lastMessagePath
    } finally {
        if (Test-Path -LiteralPath $lastMessagePath) {
            Remove-Item -LiteralPath $lastMessagePath -Force
        }
    }

    if ($result.ExitCode -ne 0) {
        throw "codex exited with code $($result.ExitCode)"
    }
}

function Invoke-CodexInitialTurn {
    param(
        [Parameter(Mandatory = $true)] [string]$Root,
        [Parameter(Mandatory = $true)] [string]$Prompt,
        [Parameter(Mandatory = $true)] [string]$LogPath
    )

    $args = @("exec")
    if (-not $RequireGitRepo) {
        $args += "--skip-git-repo-check"
    }
    $args += "-"

    $lastMessagePath = Join-Path ([System.IO.Path]::GetTempPath()) ("judge-loop-codex-last-{0}.md" -f ([guid]::NewGuid().ToString("N")))
    $codexArgs = Add-CodexOutputLastMessageArg -Arguments $args -LastMessagePath $lastMessagePath

    try {
        Write-Step "Codex: $($codexArgs -join ' ')"
        $result = Invoke-AgentCommand `
            -Root $Root `
            -Command $CodexExecutable `
            -Arguments $codexArgs `
            -StandardInput $Prompt `
            -LogPath $LogPath `
            -ConsoleOutputPath $lastMessagePath
    } finally {
        if (Test-Path -LiteralPath $lastMessagePath) {
            Remove-Item -LiteralPath $lastMessagePath -Force
        }
    }

    if ($result.ExitCode -ne 0) {
        throw "codex exited with code $($result.ExitCode)"
    }
}

function Invoke-ReviewerTurn {
    param(
        [Parameter(Mandatory = $true)] [string]$Root,
        [Parameter(Mandatory = $true)] [string]$Prompt,
        [Parameter(Mandatory = $true)] [string]$SessionId,
        [Parameter(Mandatory = $true)] [string]$ReviewPath,
        [Parameter(Mandatory = $true)] [string]$LogPath,
        [switch]$ResumeSession
    )

    if ($ResumeSession) {
        $args = @("-p", "--resume", $SessionId)
        $sessionMode = "resume"
    } else {
        $args = @("-p", "--session-id", $SessionId)
        $sessionMode = "session-id"
    }

    $args += @(
        "--permission-mode", $ReviewerPermissionMode,
        "--disallowedTools=Edit,Write"
    )

    if (-not [string]::IsNullOrWhiteSpace($ReviewerModel)) {
        $args += @("--model", $ReviewerModel)
    }

    if (-not [string]::IsNullOrWhiteSpace($ReviewerAgent)) {
        $args += @("--agent", $ReviewerAgent)
    }

    Write-Step "$ClaudeExecutable reviewer: -p --$sessionMode $SessionId"
    $result = Invoke-AgentCommand `
        -Root $Root `
        -Command $ClaudeExecutable `
        -Arguments $args `
        -StandardInput $Prompt `
        -AppendStandardInputAsArgument `
        -LogPath $LogPath `
        -StdoutPath $ReviewPath `
        -LoadProfile

    if ($result.ExitCode -ne 0) {
        throw "$ClaudeExecutable exited with code $($result.ExitCode)"
    }
}

function Get-NextRoundPaths {
    param([int]$Round)

    $name = "{0:D3}" -f $Round
    return [pscustomobject]@{
        Handoff = ".agent-review/$name-handoff.md"
        Review = ".agent-review/$name-review.md"
    }
}

function Move-CurrentRunToArchive {
    param(
        [Parameter(Mandatory = $true)] [string]$CurrentReviewDir,
        [Parameter(Mandatory = $true)] [string]$RepoRoot
    )

    if (-not (Test-Path -LiteralPath $CurrentReviewDir)) {
        return $null
    }

    $archiveRoot = Join-Path $RepoRoot ".agent-review-runs"
    New-Item -ItemType Directory -Force -Path $archiveRoot | Out-Null

    $timestamp = Get-Date -Format "yyyyMMdd-HH-mm-ss"
    $archivePath = Join-Path $archiveRoot $timestamp
    $suffix = 1
    while (Test-Path -LiteralPath $archivePath) {
        $archivePath = Join-Path $archiveRoot ("{0}-{1}" -f $timestamp, $suffix)
        $suffix++
    }

    Move-Item -LiteralPath $CurrentReviewDir -Destination $archivePath
    return $archivePath
}

function Show-CurrentStatus {
    param(
        [Parameter(Mandatory = $true)] [string]$StatePath,
        [Parameter(Mandatory = $true)] [string]$CurrentReviewDir
    )

    if (-not (Test-Path -LiteralPath $StatePath)) {
        Write-Host "No active judge-loop state."
        Write-Host "Start one with: jl -new `"your task`""
        return
    }

    $state = Read-State -Path $StatePath
    Write-Host "phase: $($state.phase)"
    Write-Host "round: $($state.round)"
    Write-Host "task: $($state.task)"
    Write-Host "handoff: $($state.handoff)"
    Write-Host "review: $($state.review)"
    if ($state.PSObject.Properties.Name -contains "lastError" -and -not [string]::IsNullOrWhiteSpace([string]$state.lastError)) {
        Write-Host "lastError: $($state.lastError)"
    }

    if (Test-Path -LiteralPath $CurrentReviewDir) {
        $files = Get-ChildItem -LiteralPath $CurrentReviewDir -File -ErrorAction SilentlyContinue |
            Select-Object Name, Length, LastWriteTime
        if ($files) {
            Write-Host ""
            $files | Format-Table -AutoSize
        }
    }
}

$repoFullPath = [System.IO.Path]::GetFullPath($RepoPath)
if (-not (Test-Path -LiteralPath $repoFullPath -PathType Container)) {
    throw "RepoPath does not exist: $repoFullPath"
}

$reviewDir = Join-Path $repoFullPath ".agent-review"
$logDir = Join-Path $reviewDir "logs"
$stateFile = Join-Path $reviewDir "state.json"

if ($Reset) {
    if (Test-Path -LiteralPath $reviewDir) {
        if ($Force) {
            Remove-Item -LiteralPath $reviewDir -Recurse -Force
            Write-Step "Removed $reviewDir"
        } else {
            $archivePath = Move-CurrentRunToArchive -CurrentReviewDir $reviewDir -RepoRoot $repoFullPath
            Write-Step "Archived current run to $archivePath"
        }
    } else {
        Write-Step "No active .agent-review directory."
    }
    return
}

if ($Status) {
    Show-CurrentStatus -StatePath $stateFile -CurrentReviewDir $reviewDir
    return
}

if (-not [string]::IsNullOrWhiteSpace($New)) {
    if (Test-Path -LiteralPath $reviewDir) {
        $archivePath = Move-CurrentRunToArchive -CurrentReviewDir $reviewDir -RepoRoot $repoFullPath
        Write-Step "Archived previous run to $archivePath"
    }
    $Task = $New
} elseif (-not [string]::IsNullOrWhiteSpace($Task) -and (Test-Path -LiteralPath $stateFile)) {
    $existingState = Read-State -Path $stateFile
    $existingPhase = [string]$existingState.phase
    if ($existingPhase -eq "done" -or $existingPhase -eq "blocked") {
        $archivePath = Move-CurrentRunToArchive -CurrentReviewDir $reviewDir -RepoRoot $repoFullPath
        Write-Step "Archived previous $existingPhase run to $archivePath"
    } else {
        throw "Active judge-loop state already exists with phase '$existingPhase'. Run 'jl' to continue it, or use 'jl -new `"your task`"' to archive it and start a new task."
    }
}

New-Item -ItemType Directory -Force -Path $reviewDir | Out-Null
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

if (-not (Test-Path -LiteralPath $stateFile)) {
    if ([string]::IsNullOrWhiteSpace($Task)) {
        throw "No state file exists. Start one with: jl -new `"your task`""
    }

    $session = if ([string]::IsNullOrWhiteSpace($ReviewerSessionId)) {
        [guid]::NewGuid().ToString()
    } else {
        $ReviewerSessionId
    }

    $state = New-InitialState -InitialTask $Task -SessionId $session
    Save-State -State $state -Path $stateFile
    Write-Step "Created $stateFile"
}

$ticks = 0
while ($ticks -lt $MaxRounds) {
    $state = Read-State -Path $stateFile
    $phase = [string]$state.phase

    if ($phase -eq "done") {
        Write-Step "State is done."
        break
    }

    if ($phase -eq "blocked") {
        Write-Step "State is blocked. Inspect .agent-review/state.json."
        break
    }

    if ($phase -eq "idle") {
        $round = 1
        $paths = Get-NextRoundPaths -Round $round
        Set-JsonProperty -Object $state -Name "phase" -Value "dev_running"
        Set-JsonProperty -Object $state -Name "round" -Value $round
        Set-JsonProperty -Object $state -Name "handoff" -Value $paths.Handoff
        Set-JsonProperty -Object $state -Name "review" -Value $paths.Review
        Set-JsonProperty -Object $state -Name "lastError" -Value $null
        Save-State -State $state -Path $stateFile

        $protocolPath = Join-Path $PSScriptRoot "prompts/codex-dev-protocol.md"
        $protocol = Get-Content -Encoding UTF8 -LiteralPath $protocolPath -Raw
        $prompt = @(
            $protocol,
            "",
            "## 本次任务",
            "",
            [string]$state.task,
            "",
            "当前 state 文件是：",
            "",
            '```text',
            ".agent-review/state.json",
            '```',
            "",
            "当前 handoff 文件是：",
            "",
            '```text',
            [string]$paths.Handoff,
            '```',
            "",
            "请开始第一轮开发。完成阶段后按协议写 handoff，并把 state.json 更新为 awaiting_review 或 done。"
        ) -join [Environment]::NewLine

        $logPath = Join-Path $logDir ("{0:D3}-codex-initial.log" -f $round)
        try {
            Invoke-CodexInitialTurn -Root $repoFullPath -Prompt $prompt -LogPath $logPath
        } catch {
            $state = Read-State -Path $stateFile
            Set-JsonProperty -Object $state -Name "phase" -Value "blocked"
            Set-JsonProperty -Object $state -Name "lastError" -Value $_.Exception.Message
            Save-State -State $state -Path $stateFile
            throw
        }

        $ticks++
        if ($Once) { break }
        continue
    }

    if ($phase -eq "awaiting_review") {
        $round = [int]$state.round
        $handoffRelative = [string]$state.handoff
        $reviewRelative = [string]$state.review
        $handoffPath = Resolve-RepoRelativePath -Root $repoFullPath -RelativePath $handoffRelative
        $reviewPath = Resolve-RepoRelativePath -Root $repoFullPath -RelativePath $reviewRelative

        if (-not (Test-Path -LiteralPath $handoffPath)) {
            throw "handoff file does not exist: $handoffRelative"
        }

        Set-JsonProperty -Object $state -Name "phase" -Value "review_running"
        Set-JsonProperty -Object $state -Name "lastError" -Value $null
        Save-State -State $state -Path $stateFile

        $reviewerProtocolPath = Join-Path $PSScriptRoot "prompts/reviewer-protocol.md"
        $reviewerProtocol = Get-Content -Encoding UTF8 -LiteralPath $reviewerProtocolPath -Raw
        $reviewerPrompt = @(
            $reviewerProtocol,
            "",
            "## 当前轮次",
            "",
            [string]$round,
            "",
            "## 需要读取的 handoff",
            "",
            '```text',
            $handoffRelative,
            '```',
            "",
            "请基于 handoff 以及当前仓库事实做 review。",
            "不要修改任何文件。",
            "直接输出 review markdown 内容即可，外部脚本会写入：",
            "",
            '```text',
            $reviewRelative,
            '```'
        ) -join [Environment]::NewLine

        $reviewLog = Join-Path $logDir ("{0:D3}-reviewer.log" -f $round)
        $reviewerSessionStarted = $false
        if ($state.PSObject.Properties.Name -contains "reviewerSessionStarted") {
            $reviewerSessionStarted = [bool]$state.reviewerSessionStarted
        } elseif ($round -gt 1) {
            $reviewerSessionStarted = $true
        }

        try {
            Invoke-ReviewerTurn `
                -Root $repoFullPath `
                -Prompt $reviewerPrompt `
                -SessionId ([string]$state.reviewerSessionId) `
                -ReviewPath $reviewPath `
                -LogPath $reviewLog `
                -ResumeSession:$reviewerSessionStarted
        } catch {
            $state = Read-State -Path $stateFile
            Set-JsonProperty -Object $state -Name "phase" -Value "blocked"
            Set-JsonProperty -Object $state -Name "lastError" -Value $_.Exception.Message
            Save-State -State $state -Path $stateFile
            throw
        }

        $state = Read-State -Path $stateFile
        Set-JsonProperty -Object $state -Name "phase" -Value "review_ready"
        Set-JsonProperty -Object $state -Name "reviewerSessionStarted" -Value $true
        Set-JsonProperty -Object $state -Name "lastError" -Value $null
        Save-State -State $state -Path $stateFile

        $ticks++
        if ($Once) { break }
        continue
    }

    if ($phase -eq "review_ready") {
        $round = [int]$state.round
        $nextRound = $round + 1
        $nextPaths = Get-NextRoundPaths -Round $nextRound
        $handoffRelative = [string]$state.handoff
        $reviewRelative = [string]$state.review
        $reviewPath = Resolve-RepoRelativePath -Root $repoFullPath -RelativePath $reviewRelative

        if (-not (Test-Path -LiteralPath $reviewPath)) {
            throw "review file does not exist: $reviewRelative"
        }

        Set-JsonProperty -Object $state -Name "phase" -Value "dev_running"
        Set-JsonProperty -Object $state -Name "round" -Value $nextRound
        Set-JsonProperty -Object $state -Name "handoff" -Value $nextPaths.Handoff
        Set-JsonProperty -Object $state -Name "review" -Value $nextPaths.Review
        Set-JsonProperty -Object $state -Name "lastError" -Value $null
        Save-State -State $state -Path $stateFile

        $codexPrompt = @(
            "继续上一轮 judge-loop 协议。不要重新展开完整协议；如需确认流程，可读取工具目录的 prompts/codex-dev-protocol.md。",
            "",
            "请读取：",
            "",
            '```text',
            $reviewRelative,
            '```',
            "",
            "处理规则：",
            "",
            "1. 只处理 P0/P1。",
            "2. P2 先不要动，除非 review 明确说它阻塞。",
            '3. 如果 reviewer 结论 OK 且任务已完成，把 `.agent-review/state.json` 改为 done。',
            "4. 如果仍需修改，完成后写下一轮 handoff：",
            "",
            '```text',
            [string]$nextPaths.Handoff,
            '```',
            "",
            "并把 state.json 改为 awaiting_review。",
            "",
            "当前 state 文件：",
            "",
            '```text',
            ".agent-review/state.json",
            '```'
        ) -join [Environment]::NewLine

        $codexLog = Join-Path $logDir ("{0:D3}-codex-after-review.log" -f $round)
        try {
            Invoke-CodexTurn -Root $repoFullPath -Prompt $codexPrompt -SessionId $CodexSessionId -LogPath $codexLog
        } catch {
            $state = Read-State -Path $stateFile
            Set-JsonProperty -Object $state -Name "phase" -Value "blocked"
            Set-JsonProperty -Object $state -Name "lastError" -Value $_.Exception.Message
            Save-State -State $state -Path $stateFile
            throw
        }

        $state = Read-State -Path $stateFile
        $nextHandoffPath = Resolve-RepoRelativePath -Root $repoFullPath -RelativePath $nextPaths.Handoff
        if ([string]$state.phase -eq "done" -and -not (Test-Path -LiteralPath $nextHandoffPath)) {
            Set-JsonProperty -Object $state -Name "round" -Value $round
            Set-JsonProperty -Object $state -Name "handoff" -Value $handoffRelative
            Set-JsonProperty -Object $state -Name "review" -Value $reviewRelative
            Save-State -State $state -Path $stateFile
        }

        $ticks++
        if ($Once) { break }
        continue
    }

    Write-Step "No transition for phase '$phase'. Waiting $PollSeconds seconds."
    Start-Sleep -Seconds $PollSeconds
    $ticks++
}

if ($ticks -ge $MaxRounds) {
    Write-Step "MaxRounds reached."
}
