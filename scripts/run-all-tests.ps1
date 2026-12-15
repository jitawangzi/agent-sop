#requires -Version 7.0
# Each suite has its own process, deadline and retained output. Serial by default.
[CmdletBinding()]
param(
    [string]$TestsRoot=(Join-Path $PSScriptRoot 'tests'),
    [string]$Suite='',
    [switch]$IncludeCompile,
    [switch]$Quiet,
    [switch]$Serial,
    [switch]$Parallel,
    [string]$DurationReport='',
    [string[]]$ToolDirectory=@(),
    [ValidateRange(0,64)][int]$MaxParallel=0,
    [ValidateRange(1,86400)][int]$SuiteTimeoutSeconds=900,
    [ValidateRange(1,86400)][int]$CompileTimeoutSeconds=1800,
    [ValidateRange(1,3600)][int]$HeartbeatSeconds=30
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'hidden-process.ps1')
. (Join-Path $PSScriptRoot 'test-execution-environment.ps1')
if ($Serial -and $Parallel) { throw 'Specify either -Serial or -Parallel, not both.' }

function Start-Suite {
    param([string]$File, [string]$Name, [string[]]$ExtraArguments=@(), [int]$Limit=$SuiteTimeoutSeconds)
    $workers=Get-AiSopSuiteWorkers $File (Join-Path $PSScriptRoot 'tests/native-harness-adapters.tests.ps1') $capacity
    $environment=$testEnvironment.environment.Clone();$environment.AI_SOP_TEST_WORKERS=[string]$workers
    $index=$script:NextIndex; $script:NextIndex++
    $outFile=Join-Path $script:LogRoot "$index.stdout.log"
    $errFile=Join-Path $script:LogRoot "$index.stderr.log"
    $failureFile=Join-Path $script:LogRoot "$index.failure.json"
    $job=[pscustomobject]@{name=$Name;file=$File;process=$null;outFile=$outFile;errFile=$errFile;failureFile=$failureFile;diagnostic='';limit=$Limit;workers=$workers}
    try {
        $heartbeat=if ($Quiet) { 0 } else { $HeartbeatSeconds }
        # 每套夹具自行建立会话；父任务临时注入的调用标识不能覆盖夹具身份。
        $job.process=Start-AiSopHiddenProcess -FilePath (Get-Process -Id $PID).Path -ArgumentList (@('-NoProfile','-File',$File)+$ExtraArguments) -Environment $environment -RedirectStandardOutput $outFile -RedirectStandardError $errFile -FailurePath $failureFile -TimeoutSeconds $Limit -HeartbeatSeconds $heartbeat -Label $Name -CloseStandardInput -PassThru
        if (-not $Quiet) { Write-Host "START $Name pid=$($job.process.Id) limit=$($Limit)s" -ForegroundColor Cyan }
    } catch { $job.diagnostic="PROCESS_START_FAILED: $($_.Exception.Message)" }
    return $job
}

function Complete-Suite {
    param($Job)
    $code=-1; $duration=0; $diagnostic=$Job.diagnostic
    if ($Job.process) {
        $disposeError='';try{$Job.process.Dispose()}catch{$disposeError=$_.Exception.Message}
        $facts=Get-AiSopProcessFacts $Job.process -DisposeError $disposeError
        $code=$facts.exitCode; $duration=$Job.process.Clock.ElapsedMilliseconds
        $diagnostic=(@($facts.diagnostic,$facts.resultError,$facts.cleanupDiagnostic)|Where-Object {$_}) -join '; '
        if(-not $facts.cleanupConfirmed -or $facts.resultError){$code=125;if(-not $diagnostic){$diagnostic='PROCESS_CLEANUP_UNCONFIRMED'}}
    }
    $outcome=if ($code -eq 0) { 'PASSED' } elseif ($code -eq 124 -and $diagnostic -like 'PROCESS_TIMED_OUT:*') { 'TIMED_OUT' } else { 'FAILED' }
    $result=[pscustomobject]@{
        Name=$Job.name; File=$Job.file; ExitCode=$code; Passed=($code -eq 0); Outcome=$outcome
        DurationMs=$duration; TimeoutSeconds=$Job.limit; Workers=$Job.workers; Diagnostic=$diagnostic; OutFile=$Job.outFile; ErrFile=$Job.errFile; FailureFile=$Job.failureFile
    }
    $script:Results.Add($result)
    # Incremental diagnostic report, not workflow evidence. Preserve on failure.
    [IO.File]::WriteAllText((Join-Path $script:LogRoot 'results.json'), (ConvertTo-Json -InputObject @($script:Results.ToArray()) -Depth 5))
    if (-not $Quiet -or -not $result.Passed) {
        $color=if ($result.Passed) { 'Green' } else { 'Red' }
        Write-Host ("{0,-42} {1}  {2} ms" -f $result.Name,$outcome,$duration) -ForegroundColor $color
        if (-not $result.Passed) {
            if ($diagnostic) { Write-Host $diagnostic -ForegroundColor Red }
            foreach ($path in @($Job.outFile,$Job.errFile)) {
                try {
                    if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Tail 10 | ForEach-Object { Write-Host "        $_" } }
                } catch { Write-Host "        LOG_TAIL_UNAVAILABLE: $($_.Exception.Message)" }
            }
            Write-Host "Logs: stdout=$($Job.outFile) stderr=$($Job.errFile)"
        }
    }
}

# Discover test files. Auto-includes any future *.tests.ps1 with no list
# maintenance. Standard-flow suites live in .ai-sop/scripts/tests; L2 stack
# suites live in .ai-stack/scripts/tests; project-domain suites live in
# .ai-workspace/scripts/tests. Extra layer test roots are only appended when
# TestsRoot is the default (.ai-sop/scripts/tests), so explicit -TestsRoot
# overrides (used by the run-all-tests self-test with a temp dir) stay isolated.
$defaultTestRoot = Join-Path $PSScriptRoot "tests"
$testRoots = @($TestsRoot)
if ($TestsRoot -eq $defaultTestRoot) {
    # Installed layout: <workspace>/.ai-sop/scripts  -> parent/parent is workspace.
    # This repo layout: <workspace>/scripts -> parent/parent can be empty on some hosts.
    $sopParent = Split-Path -Parent $PSScriptRoot
    $projectRoot = if (-not [string]::IsNullOrWhiteSpace($sopParent)) {
        Split-Path -Parent $sopParent
    } else {
        ""
    }
    if (-not [string]::IsNullOrWhiteSpace($projectRoot)) {
        $stackTestRoot = Join-Path $projectRoot ".ai-stack/scripts/tests"
        if (Test-Path -LiteralPath $stackTestRoot) { $testRoots += $stackTestRoot }
        $projectTestRoot = Join-Path $projectRoot ".ai-workspace/scripts/tests"
        if (Test-Path -LiteralPath $projectTestRoot) { $testRoots += $projectTestRoot }
    }
}
$allFiles = @(
    foreach ($tr in $testRoots) {
        Get-ChildItem -LiteralPath $tr -Filter *.tests.ps1 -File -ErrorAction SilentlyContinue
    }
) | Sort-Object Name
if ($Suite) {
    $allFiles = @($allFiles | Where-Object {
        $_.BaseName -like "*$Suite*" -or $_.Name -like "*$Suite*"
    })
}

# 历史时长只影响并行启动次序，不参与发现、通过判定或超时预算。
$schedule='NAME';$scheduleDiagnostic=''
if($Parallel -and $DurationReport){
    try{
        $history=Get-Content -LiteralPath $DurationReport -Raw|ConvertFrom-Json -AsHashtable -NoEnumerate
        if($history -isnot [System.Collections.IList]){throw 'Expected results array'}
        $durations=[Collections.Generic.Dictionary[string,double]]::new([StringComparer]::Ordinal)
        foreach($record in $history){
            if($record -isnot [System.Collections.IDictionary] -or $record.Name -isnot [string] -or $record.DurationMs -isnot [ValueType] -or $record.DurationMs -is [bool]){throw 'Invalid duration entry'}
            $duration=[double]$record.DurationMs
            if(-not [double]::IsFinite($duration) -or $duration -lt 0){throw 'Invalid duration value'}
            if(-not $durations.ContainsKey($record.Name) -or $duration -gt $durations[$record.Name]){$durations[$record.Name]=$duration}
        }
        $allFiles=@($allFiles|Sort-Object @{Expression={if($durations.ContainsKey($_.BaseName)){$durations[$_.BaseName]}else{0}};Descending=$true},Name)
        $schedule='LONGEST_FIRST'
    }catch{$scheduleDiagnostic='DURATION_REPORT_IGNORED: '+$_.Exception.Message;Write-Warning $scheduleDiagnostic}
}


$script:LogRoot=Join-Path ([IO.Path]::GetTempPath()) ('ai-sop-tests-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($script:LogRoot) | Out-Null
[IO.File]::WriteAllText((Join-Path $script:LogRoot 'results.json'), '[]')
$script:NextIndex=0
$wallClock=[Diagnostics.Stopwatch]::StartNew()
$script:Results=[Collections.Generic.List[object]]::new()
$jobs=[Collections.Generic.List[object]]::new()
$queue=[Collections.Generic.Queue[object]]::new()
foreach ($file in $allFiles) { $queue.Enqueue($file) }
$capacity=if (-not $Parallel) { 1 } elseif ($MaxParallel -gt 0) { $MaxParallel } else { 4 }
# 全量默认入口探测版本；显式夹具目录只解析路径，避免嵌套运行器重复启动版本进程。
$testEnvironment=Get-AiSopTestEnvironment -ToolDirectory $ToolDirectory -ReportDirectory $script:LogRoot -ReadVersions:($TestsRoot -eq $defaultTestRoot)
@{tools=$testEnvironment.tools;cleanupUnconfirmed=$testEnvironment.cleanupUnconfirmed;limits=$testEnvironment.limits}|ConvertTo-Json -Depth 6|Set-Content (Join-Path $script:LogRoot environment.json)
@{policy=$schedule;diagnostic=$scheduleDiagnostic;maxParallel=$capacity;suiteTimeoutSeconds=$SuiteTimeoutSeconds;files=@($allFiles.FullName)}|ConvertTo-Json -Depth 5|Set-Content (Join-Path $script:LogRoot schedule.json)
if (-not $Quiet) {
    Write-Host "Running $($allFiles.Count) test suite(s), max concurrent=$capacity; per-suite limit=$($SuiteTimeoutSeconds)s" -ForegroundColor Cyan
    Write-Host "Test logs: $script:LogRoot"
}
try {
    while ($queue.Count -or $jobs.Count) {
        while ($queue.Count) {
            $used=0;foreach($active in $jobs){$used+=$active.workers}
            $required=Get-AiSopSuiteWorkers $queue.Peek().FullName (Join-Path $PSScriptRoot 'tests/native-harness-adapters.tests.ps1') $capacity
            if($used+$required -gt $capacity){break}
            $file=$queue.Dequeue()
            $jobs.Add((Start-Suite -File $file.FullName -Name $file.BaseName))
        }
        # Poll every active suite, so parallel deadlines run from launch time,
        # even when an earlier suite hangs.
        foreach ($job in @($jobs.ToArray())) {
            if (-not $job.process -or $job.process.Poll()) {
                Complete-Suite $job
                [void]$jobs.Remove($job)
            }
        }
        if ($jobs.Count) { [Threading.Thread]::Sleep(100) }
    }
    if ($IncludeCompile) {
        $projectRoot=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $compileSpec=$null
        # 1. Prefer host-declared compile profile in .ai-workspace/context/verification-commands.json (domain/build-tool agnostic)
        $vcPath=Join-Path $projectRoot '.ai-workspace/context/verification-commands.json'
        if (Test-Path -LiteralPath $vcPath -PathType Leaf) {
            try {
                $vcDoc=Get-Content -LiteralPath $vcPath -Raw | ConvertFrom-Json
                if ($vcDoc.PSObject.Properties['commands'] -and $null -ne $vcDoc.commands -and $vcDoc.commands.PSObject.Properties['compile'] -and $null -ne $vcDoc.commands.compile) {
                    $c=$vcDoc.commands.compile
                    if ($c.PSObject.Properties['executable'] -and -not [string]::IsNullOrWhiteSpace([string]$c.executable)) {
                        $cArgs=if ($c.PSObject.Properties['arguments'] -and $null -ne $c.arguments) { @($c.arguments | ForEach-Object { [string]$_ }) } else { @() }
                        $cWorkDir=if ($c.PSObject.Properties['workingDirectory'] -and -not [string]::IsNullOrWhiteSpace([string]$c.workingDirectory)) {
                            if ([IO.Path]::IsPathRooted([string]$c.workingDirectory)) { [string]$c.workingDirectory } else { Join-Path $projectRoot ([string]$c.workingDirectory) }
                        } else { $projectRoot }
                        $compileSpec=@{ Name='compile'; Executable=[string]$c.executable; Arguments=$cArgs; WorkingDirectory=$cWorkDir }
                    }
                }
            } catch {}
        }
        # 2. Fall back to Gradle wrapper
        if ($null -eq $compileSpec) {
            $gradlew=Join-Path $projectRoot 'gradlew.bat'
            if (-not (Test-Path -LiteralPath $gradlew)) { $gradlew=Join-Path $projectRoot 'gradlew' }
            if (Test-Path -LiteralPath $gradlew) {
                $compileSpec=@{ Name='compileJava'; Executable=$gradlew; Arguments=@('compileJava'); WorkingDirectory=$projectRoot }
            }
        }
        # 3. Fall back to Maven (mvnw/mvn) when pom.xml exists
        if ($null -eq $compileSpec -and (Test-Path -LiteralPath (Join-Path $projectRoot 'pom.xml') -PathType Leaf)) {
            $mvnExec=$null
            if ([OperatingSystem]::IsWindows()) {
                foreach ($cand in @('mvnw.cmd','mvnw.bat')) {
                    $p=Join-Path $projectRoot $cand
                    if (Test-Path -LiteralPath $p -PathType Leaf) { $mvnExec=$p; break }
                }
            } else {
                $p=Join-Path $projectRoot 'mvnw'
                if (Test-Path -LiteralPath $p -PathType Leaf) { $mvnExec=$p }
            }
            if (-not $mvnExec) {
                $mvnCmd=Get-Command mvn -ErrorAction SilentlyContinue
                if ($null -ne $mvnCmd) { $mvnExec=$mvnCmd.Source }
            }
            if ($mvnExec) {
                $compileSpec=@{ Name='compileJava'; Executable=$mvnExec; Arguments=@('-B','-DskipTests','compile'); WorkingDirectory=$projectRoot }
            }
        }
        if ($null -ne $compileSpec) {
            # Pass executable + argument array via JSON file so arguments with quotes/spaces are never shell-interpolated.
            $specFile=Join-Path $script:LogRoot 'compile-spec.json'
            [IO.File]::WriteAllText($specFile, ($compileSpec | ConvertTo-Json -Depth 6))
            $worker=Join-Path $script:LogRoot 'compile.ps1'
            [IO.File]::WriteAllText($worker, 'param([string]$SpecFile) $ErrorActionPreference="Stop"; $s=Get-Content -LiteralPath $SpecFile -Raw | ConvertFrom-Json; Set-Location -LiteralPath $s.WorkingDirectory; $a=@($s.Arguments); & $s.Executable @a; exit $LASTEXITCODE')
            $job=Start-Suite -File $worker -Name $compileSpec.Name -ExtraArguments @($specFile) -Limit $CompileTimeoutSeconds
            $jobs.Add($job)
            if ($job.process) { $job.process.WaitForExit() }
            Complete-Suite $job
            [void]$jobs.Remove($job)
        } else { Write-Host "No supported build entry (verification-commands.json compile / gradlew / pom.xml) found under $projectRoot; skipping compile." -ForegroundColor Yellow }
    }
} finally {
    # Also runs on interruption/runner error; Dispose never waits indefinitely.
    foreach ($job in $jobs) { if ($job.process) { $job.process.Dispose() } }
}
$environmentFailed=$testEnvironment.cleanupUnconfirmed -gt 0
$failed=@($script:Results | Where-Object { -not $_.Passed }).Count
$passed=$script:Results.Count - $failed
@{outcome=if($failed -or $environmentFailed){'FAILED'}else{'PASSED'};environmentCleanupUnconfirmed=$testEnvironment.cleanupUnconfirmed;environmentReport=(Join-Path $script:LogRoot environment.json);elapsedMs=$wallClock.ElapsedMilliseconds;discovered=$allFiles.Count;executed=$script:Results.Count;passed=$passed;failed=$failed;schedule=$schedule;maxParallel=$capacity}|ConvertTo-Json|Set-Content (Join-Path $script:LogRoot summary.json)
if (-not $Quiet -or $failed -or $environmentFailed) {
    Write-Host "$passed/$($script:Results.Count) checks passed; results: $(Join-Path $script:LogRoot 'results.json')"
}
if($environmentFailed){
    Write-Host "ENVIRONMENT_CLEANUP_UNCONFIRMED: $($testEnvironment.cleanupUnconfirmed) version probe(s); run FAILED despite individual suite outcomes. Inspect $(Join-Path $script:LogRoot environment.json)" -ForegroundColor Red
}
if ($failed -or $environmentFailed) { exit 1 } else { exit 0 }
