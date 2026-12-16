Set-StrictMode -Version Latest

$script:UseColor = $true
$script:Automatic = $false
$script:PassedChecks = 0
$script:FailedChecks = 0
$script:StoppedServices = [System.Collections.Generic.HashSet[string]]::new()

function Initialize-DemoSupport {
    [CmdletBinding()]
    param(
        [switch]$NoColor,
        [switch]$Auto
    )

    $script:UseColor = -not $NoColor
    $script:Automatic = $Auto
    $script:PassedChecks = 0
    $script:FailedChecks = 0
    $script:StoppedServices.Clear()
}

function Write-DemoText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message,
        [ValidateSet('Info', 'Success', 'Warning', 'Error', 'Insight', 'Plain')]
        [string]$Kind = 'Plain'
    )

    if (-not $script:UseColor -or $Kind -eq 'Plain') {
        Write-Host $Message
        return
    }

    $color = switch ($Kind) {
        'Info' { 'Cyan' }
        'Success' { 'Green' }
        'Warning' { 'Yellow' }
        'Error' { 'Red' }
        'Insight' { 'Magenta' }
        default { 'White' }
    }
    Write-Host $Message -ForegroundColor $color
}

function Write-DemoHeading {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Title)

    Write-DemoText ''
    Write-DemoText ('=' * 68) -Kind Info
    Write-DemoText ("  $Title") -Kind Info
    Write-DemoText ('=' * 68) -Kind Info
}

function Pause-Demo {
    [CmdletBinding()]
    param([string]$Prompt = 'Press Enter to continue')

    if (-not $script:Automatic) {
        Read-Host $Prompt | Out-Null
    }
}

function Add-DemoPass {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)

    $script:PassedChecks++
    Write-DemoText "[PASS] $Message" -Kind Success
}

function Add-DemoFailure {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)

    $script:FailedChecks++
    Write-DemoText "[FAIL] $Message" -Kind Error
}

function Get-DemoSummary {
    [CmdletBinding()]
    param()

    return [pscustomobject]@{
        Passed = $script:PassedChecks
        Failed = $script:FailedChecks
        Total  = $script:PassedChecks + $script:FailedChecks
    }
}

function Assert-DemoCondition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$SuccessMessage,
        [Parameter(Mandatory)][string]$FailureMessage
    )

    if ($Condition) {
        Add-DemoPass $SuccessMessage
        return
    }

    Add-DemoFailure $FailureMessage
    throw $FailureMessage
}

function Assert-LocalComposeEnvironment {
    [CmdletBinding()]
    param()

    $context = (& docker context show 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        throw "Docker is not available. $context"
    }

    if ($context -notin @('default', 'desktop-linux')) {
        throw "Refusing to change dependencies in Docker context '$context'. Use the local Docker Desktop context."
    }

    $services = @(& docker compose config --services 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Could not read the local Docker Compose configuration: $($services -join [Environment]::NewLine)"
    }

    $required = @('catalog-postgres', 'effective-menu-postgres', 'kafka', 'redis', 'catalog-service', 'effective-menu-service')
    $missing = @($required | Where-Object { $_ -notin $services })
    if ($missing.Count -gt 0) {
        throw "This directory is not the expected local integration stack. Missing service(s): $($missing -join ', ')."
    }
}

function Invoke-DemoHttp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [object]$Body,
        [int[]]$ExpectedStatus = @(200)
    )

    $parameters = @{
        Method      = $Method
        Uri         = $Uri
        ErrorAction = 'Stop'
    }
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        # Windows PowerShell 5.1 otherwise tries to use the retired Internet
        # Explorer engine for Invoke-WebRequest.
        $parameters.UseBasicParsing = $true
    }

    if ($null -ne $Body) {
        $parameters.ContentType = 'application/json'
        $parameters.Body = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 20 -Compress }
    }

    try {
        $response = Invoke-WebRequest @parameters
        $statusCode = [int]$response.StatusCode
        $content = if ($response.Content -is [byte[]]) {
            [System.Text.Encoding]::UTF8.GetString($response.Content)
        } else {
            [string]$response.Content
        }
    } catch {
        # Windows PowerShell throws for 4xx/5xx, while PowerShell 7 can opt out.
        # Reading the response explicitly keeps expected health/readiness checks
        # portable without concealing an unexpected network failure.
        $webResponse = if ($_.Exception.PSObject.Properties.Match('Response').Count -gt 0) {
            $_.Exception.Response
        } else {
            $null
        }
        if ($null -eq $webResponse) {
            throw "HTTP $Method $Uri could not be completed: $($_.Exception.Message)"
        }
        $statusCode = [int]$webResponse.StatusCode
        $reader = [System.IO.StreamReader]::new($webResponse.GetResponseStream())
        try {
            $content = $reader.ReadToEnd()
        } finally {
            $reader.Dispose()
            $webResponse.Dispose()
        }
    }

    if ($statusCode -notin $ExpectedStatus) {
        throw "HTTP $Method $Uri returned $statusCode, expected $($ExpectedStatus -join ' or '). Response: $content"
    }

    Write-Verbose "HTTP $Method $Uri -> ${statusCode}: $content"
    $json = if ([string]::IsNullOrWhiteSpace($content)) { $null } else { $content | ConvertFrom-Json }
    return [pscustomobject]@{ StatusCode = $statusCode; Body = $json; RawContent = $content }
}

function Wait-ForCondition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][scriptblock]$Condition,
        [Parameter(Mandatory)][string]$Description,
        [int]$TimeoutSeconds = 90,
        [int]$PollIntervalMilliseconds = 1000
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $lastError = $null

    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $result = & $Condition
            if ($result) {
                return $result
            }
        } catch {
            $lastError = $_.Exception.Message
        }
        Start-Sleep -Milliseconds $PollIntervalMilliseconds
    }

    $diagnostic = if ($lastError) { " Last observed error: $lastError" } else { '' }
    throw "Timed out after $TimeoutSeconds seconds waiting for $Description.$diagnostic"
}

function Wait-ForHealth {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Url,
        [int]$TimeoutSeconds = 90
    )

    Wait-ForCondition -Description "health endpoint $Url" -TimeoutSeconds $TimeoutSeconds -Condition {
        $health = (Invoke-DemoHttp -Method GET -Uri $Url -ExpectedStatus @(200)).Body
        return $health.status -eq 'UP'
    } | Out-Null
}

function Invoke-PostgresSql {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('catalog-postgres', 'effective-menu-postgres')][string]$Service,
        [Parameter(Mandatory)][string]$Sql
    )

    $user = if ($Service -eq 'catalog-postgres') { 'catalog_app' } else { 'effective_menu_app' }
    $database = if ($Service -eq 'catalog-postgres') { 'catalog_command_db' } else { 'effective_menu_db' }
    $output = @(& docker compose exec -T $Service psql -qAt -v ON_ERROR_STOP=1 -U $user -d $database -c $Sql 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "PostgreSQL query failed for ${Service}: $($output -join [Environment]::NewLine)"
    }
    return (($output | Out-String).Trim())
}

function Stop-LocalService {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('kafka', 'redis', 'effective-menu-postgres')][string]$Service)

    Write-DemoText "Stopping local dependency: $Service" -Kind Warning
    & docker compose stop $Service | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "Could not stop $Service."
    }
    [void]$script:StoppedServices.Add($Service)
}

function Start-LocalService {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('kafka', 'redis', 'effective-menu-postgres')][string]$Service)

    Write-DemoText "Restoring local dependency: $Service" -Kind Info
    & docker compose start $Service | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "Could not start $Service."
    }
    [void]$script:StoppedServices.Remove($Service)
}

function Restore-LocalServices {
    [CmdletBinding()]
    param()

    $servicesToRestore = [System.Collections.Generic.List[string]]::new()
    foreach ($service in $script:StoppedServices) {
        $servicesToRestore.Add($service)
    }
    foreach ($service in $servicesToRestore) {
        try {
            Start-LocalService $service
        } catch {
            Write-DemoText "Recovery attempt for $service failed: $($_.Exception.Message)" -Kind Error
        }
    }
}

function Get-ComposeServiceState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Service)

    $state = (& docker compose ps -a --format '{{.State}}' $Service 2>&1 | Select-Object -First 1 | Out-String).Trim()
    # Docker Compose returns exit code 1 for some stopped containers even though
    # it successfully reports their state as "exited". Treat a recognised Docker
    # state as valid output; reject actual command errors such as an unknown service.
    if ($state -notmatch '^(running|exited|created|restarting|paused|dead|removing)$') {
        throw "Could not read Docker Compose state for ${Service}: $state"
    }
    return $state
}

function Publish-KafkaPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Payload,
        [string]$Topic = 'catalog.menu-item.changed'
    )

    # The fixture starts from a real outbox payload. This command only writes that
    # explicit demonstration message to the local Kafka topic.
    $Payload | & docker compose exec -T kafka /opt/kafka/bin/kafka-console-producer.sh `
        --bootstrap-server localhost:19092 --topic $Topic
    if ($LASTEXITCODE -ne 0) {
        throw "Could not publish the controlled payload to Kafka topic $Topic."
    }
}

Export-ModuleMember -Function @(
    'Initialize-DemoSupport', 'Write-DemoText', 'Write-DemoHeading', 'Pause-Demo',
    'Add-DemoPass', 'Add-DemoFailure', 'Get-DemoSummary', 'Assert-DemoCondition',
    'Assert-LocalComposeEnvironment', 'Invoke-DemoHttp', 'Wait-ForCondition',
    'Wait-ForHealth', 'Invoke-PostgresSql', 'Stop-LocalService', 'Start-LocalService',
    'Restore-LocalServices', 'Get-ComposeServiceState', 'Publish-KafkaPayload'
)
