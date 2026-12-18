# Purpose: resilience test of the local deployment. While kubernetes/load-test.py keeps users connected, this script
# breaks one component at a time (delete a Pod) and writes the time of each step to a CSV file, so the failures seen
# by the users (load-test.py --events) can be matched with what was broken.
#
# Before the scenarios, PHP and Backend are brought down to 1 copy (autoscaler minimum set to 1 for the test), so
# scenarios 1-2 show what happens without a second copy; base/hpa.yaml keeps 2 copies minimum in normal operation.
# Scenarios, in this order:
#   1. the only copy of PHP is deleted
#   2. the only copy of the Backend is deleted
#   3. the autoscaler minimum of PHP and Backend is raised to 2
#   4. one of the 2 copies of PHP is deleted
#   5. one of the 2 copies of the Backend is deleted
#   6. MySQL is restarted                         (single copy)
#   7. Redis is restarted                         (single copy: PHP sessions are lost, so this one comes last)
# At the end, the autoscaler minimums are set back to their values from before the test.
#
# Usage (repository root, local cluster only), in a 2nd terminal once the load test is running:
#   .\kubernetes\resilience-test.ps1 -EventsFile events.csv -Log resilience-log.csv
# -EventsFile: wait until load-test.py has started writing this file before breaking anything.

param(
    [string]$Namespace = "learnagement",
    [string]$EventsFile = "",
    [string]$Log = "resilience-log.csv",
    [int]$StartDelaySeconds = 40,   # after the load test starts: ramp-up (20 s) + some normal traffic
    [int]$SettleSeconds = 30        # normal traffic kept after each recovery, before the next failure
)

$ErrorActionPreference = "Stop"

$context = (kubectl config current-context).Trim()
if ($context -notmatch "^(docker-desktop|kind-.*|minikube)$") {
    throw "Context '$context' does not look like a LOCAL cluster. This script deletes Pods: stop here."
}

function Now { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0 }

function Write-Step([string]$name) {
    $time = Now
    # Invariant culture: a decimal point, not a comma (French Windows), so the CSV keeps 2 columns.
    $line = [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:F3},{1}", $time, $name)
    Add-Content -Path $Log -Value $line -Encoding utf8
    Write-Host ("[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $name) -ForegroundColor Cyan
}

# Pods of an application that are Ready and not being deleted.
function Get-ReadyPods([string]$app) {
    $pods = (kubectl -n $Namespace get pods -l "app.kubernetes.io/name=$app" -o json | ConvertFrom-Json).items
    @($pods | Where-Object {
        -not $_.metadata.deletionTimestamp -and
        ($_.status.conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" })
    } | ForEach-Object { $_.metadata.name })
}

function Wait-Ready([string]$app, [int]$count, [string[]]$notNamed = @(), [int]$timeoutSeconds = 600) {
    $deadline = (Get-Date).AddSeconds($timeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $ready = Get-ReadyPods $app | Where-Object { $notNamed -notcontains $_ }
        if (@($ready).Count -ge $count) { return }
        Start-Sleep -Milliseconds 500
    }
    throw "$app : $count ready copies not reached within $timeoutSeconds s"
}

# Delete one Pod of $app, then wait until $app has $count ready copies again, none of them the deleted one.
function Remove-OnePod([string]$app, [int]$count, [string]$step) {
    $victim = @(Get-ReadyPods $app)[0]
    if (-not $victim) { throw "$app : no ready Pod to delete" }
    Write-Step "$step-deleted"
    kubectl -n $Namespace delete pod $victim --wait=false | Out-Null
    Wait-Ready $app $count @($victim)
    Write-Step "$step-recovered"
    Start-Sleep -Seconds $SettleSeconds
}

function Set-HpaMin([string]$name, [int]$min) {
    $patch = '{"spec":{"minReplicas":' + $min + '}}'
    kubectl -n $Namespace patch hpa $name --type merge -p $patch.Replace('"', '\"') | Out-Null
}

# Lower the autoscaler minimum of $app to 1 and keep a single copy: no other Pod left, not even one shutting down.
function Set-SingleCopy([string]$app, [int]$timeoutSeconds = 300) {
    Set-HpaMin $app 1
    kubectl -n $Namespace scale deployment $app --replicas=1 | Out-Null
    $deadline = (Get-Date).AddSeconds($timeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $all = @((kubectl -n $Namespace get pods -l "app.kubernetes.io/name=$app" -o json | ConvertFrom-Json).items)
        if ($all.Count -eq 1 -and @(Get-ReadyPods $app).Count -eq 1) { return }
        Start-Sleep -Seconds 1
    }
    throw "$app : still more than 1 copy after $timeoutSeconds s (autoscaler adding copies because of CPU load?)"
}

Set-Content -Path $Log -Value "time,step" -Encoding utf8
$originalMin = @{}
foreach ($hpa in "front-php", "backend") {
    $originalMin[$hpa] = [int](kubectl -n $Namespace get hpa $hpa -o jsonpath='{.spec.minReplicas}')
}

try {
    Write-Host "Bringing front-php and backend down to 1 copy for scenarios 1-2..."
    Set-SingleCopy "front-php"
    Set-SingleCopy "backend"

    if ($EventsFile) {
        Write-Host "Waiting for load-test.py to start writing $EventsFile ..."
        while (-not (Test-Path $EventsFile) -or (Get-Content $EventsFile -TotalCount 2).Count -lt 2) {
            Start-Sleep -Seconds 1
        }
    }
    Write-Host "Normal traffic for $StartDelaySeconds s before the first failure..."
    Start-Sleep -Seconds $StartDelaySeconds
    $php = @(Get-ReadyPods "front-php").Count
    $backend = @(Get-ReadyPods "backend").Count
    Write-Step ("start php={0} backend={1}" -f $php, $backend)
    if ($php -ne 1 -or $backend -ne 1) {
        throw "Expected 1 copy of each before scenario 1 (the autoscaler added copies: lower the load and retry)"
    }

    Remove-OnePod "front-php" 1 "1-php-only-copy"
    Remove-OnePod "backend" 1 "2-backend-only-copy"

    Write-Step "3-min2-requested"
    Set-HpaMin "front-php" 2
    Set-HpaMin "backend" 2
    Wait-Ready "front-php" 2
    Wait-Ready "backend" 2
    Write-Step "3-min2-ready"
    Start-Sleep -Seconds $SettleSeconds

    Remove-OnePod "front-php" 2 "4-php-one-of-2"
    Remove-OnePod "backend" 2 "5-backend-one-of-2"

    Write-Step "6-mysql-deleted"
    kubectl -n $Namespace delete pod mysql-0 --wait=false | Out-Null
    Wait-Ready "mysql" 1 @() 900
    Write-Step "6-mysql-ready"
    Wait-Ready "backend" 2
    Write-Step "6-mysql-recovered"
    Start-Sleep -Seconds $SettleSeconds

    Remove-OnePod "redis" 1 "7-redis"
    Write-Step "end"
}
finally {
    foreach ($hpa in $originalMin.Keys) { Set-HpaMin $hpa $originalMin[$hpa] }
    Write-Host "Autoscaler minimums restored: front-php=$($originalMin['front-php']) backend=$($originalMin['backend'])"
}
