[CmdletBinding()]
param(
    [switch]$Auto,
    [switch]$NoColor,
    [ValidateSet('All', 'Redis', 'Kafka', 'Duplicate', 'Stale', 'Database')][string]$Scenario = 'All',
    [ValidateRange(20, 300)][int]$TimeoutSeconds = 120
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'DemoSupport.psm1') -Force -DisableNameChecking
Initialize-DemoSupport -NoColor:$NoColor -Auto:$Auto

$catalogUrl = 'http://localhost:8080'
$effectiveMenuUrl = 'http://localhost:8081'

function Get-CustomerMenu {
    param([long]$OutletId)
    return (Invoke-DemoHttp -Method GET -Uri "$effectiveMenuUrl/api/v1/outlets/$OutletId/menu").Body
}

function Find-MenuItem {
    param($Menu, [long]$MenuItemId)
    return @($Menu.effectiveMenu.items | Where-Object { [long]$_.id -eq $MenuItemId }) | Select-Object -First 1
}

function Wait-ForFixtureMenu {
    param([long]$OutletId, [long]$MenuItemId, [decimal]$ExpectedPrice)
    return Wait-ForCondition -Description "customer menu for outlet $OutletId" -TimeoutSeconds $TimeoutSeconds -Condition {
        try {
            $item = Find-MenuItem (Get-CustomerMenu $OutletId) $MenuItemId
            if ($null -ne $item -and [decimal]$item.price -eq $ExpectedPrice) { return $item }
        } catch {
            # The outlet initialization event is asynchronous.
        }
        return $false
    }
}

function New-FailureFixture {
    $suffix = [Guid]::NewGuid().ToString('N').Substring(0, 8).ToUpperInvariant()
    $chain = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains" -ExpectedStatus @(201) -Body @{
            businessCode = "RESILIENCE-$suffix"
            displayName = "Resilience demonstration $suffix"
        }).Body
    $menuGroup = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-groups" -ExpectedStatus @(201) -Body @{ displayName = 'Reliability menu' }).Body
    $menuGroup = (Invoke-DemoHttp -Method PATCH -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-groups/$($menuGroup.id)" -Body @{
            version = $menuGroup.version
            status = 'ACTIVE'
        }).Body
    $item = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-items" -ExpectedStatus @(201) -Body @{
            businessCode = "RESILIENCE-BURGER-$suffix"
            itemName = 'Resilience Burger'
            itemPrice = 10
            menuGroupId = $menuGroup.id
        }).Body
    $item = (Invoke-DemoHttp -Method PATCH -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-items/$($item.id)" -Body @{
            expectedVersion = $item.version
            status = 'ACTIVE'
        }).Body
    $outlet = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/outlets" -ExpectedStatus @(201) -Body @{
            displayName = 'Resilience Outlet'
            outletCode = "RESILIENCE-OUTLET-$suffix"
            currencyCode = 'EUR'
            timezone = 'Europe/Berlin'
            menuGroupId = $menuGroup.id
        }).Body
    $outlet = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/outlets/$($outlet.id)/activation" -Body @{ expectedVersion = $outlet.version }).Body
    Wait-ForFixtureMenu -OutletId $outlet.id -MenuItemId $item.id -ExpectedPrice 10 | Out-Null

    return [pscustomobject]@{
        ChainId = [long]$chain.id
        OutletId = [long]$outlet.id
        ItemId = [long]$item.id
        ItemVersion = [long]$item.version
        Price = [decimal]10
    }
}

function Update-FixturePrice {
    param(
        [Parameter(Mandatory)]$Fixture,
        [Parameter(Mandatory)][decimal]$Price
    )

    $updated = (Invoke-DemoHttp -Method PATCH -Uri "$catalogUrl/api/v1/restaurant-chains/$($Fixture.ChainId)/menu-items/$($Fixture.ItemId)" -Body @{
            expectedVersion = $Fixture.ItemVersion
            price = $Price
        }).Body
    $Fixture.ItemVersion = [long]$updated.version
    $Fixture.Price = $Price
    return $updated
}

function Get-EffectiveMetrics {
    return (Invoke-DemoHttp -Method GET -Uri "$effectiveMenuUrl/actuator/effective-menu").Body
}

function Get-OutboxRecord {
    param([long]$ItemId, [long]$Version, [long]$OutletId)
    # The event's outlet target is the Kafka key. The older outlet_id table
    # column remains nullable and is not part of the delivery contract.
    $row = Invoke-PostgresSql -Service 'catalog-postgres' -Sql "SELECT id || '|' || status || '|' || retry_count || '|' || COALESCE(published_at::text, '') FROM outbox_event WHERE aggregate_id = $ItemId AND aggregate_version = $Version AND kafka_key = '$OutletId' ORDER BY id DESC LIMIT 1;"
    if ([string]::IsNullOrWhiteSpace($row)) { return $null }
    $parts = $row.Split('|', 4)
    return [pscustomobject]@{ Id = [long]$parts[0]; Status = $parts[1]; RetryCount = [long]$parts[2]; PublishedAt = $parts[3] }
}

function Invoke-RedisScenario {
    param([Parameter(Mandatory)]$Fixture)

    Write-DemoHeading 'SCENARIO 1: REDIS CACHE OUTAGE'
    $beforeMetrics = Get-EffectiveMetrics
    $baseline = Get-CustomerMenu $Fixture.OutletId
    $baselineItem = Find-MenuItem $baseline $Fixture.ItemId
    Assert-DemoCondition -Condition ($null -ne $baselineItem) -SuccessMessage 'A durable customer menu snapshot exists before the cache outage.' -FailureMessage 'The fixture menu was not available before stopping Redis.'

    Stop-LocalService 'redis'
    Wait-ForCondition -Description 'Redis to stop' -TimeoutSeconds 30 -Condition { (Get-ComposeServiceState 'redis') -ne 'running' } | Out-Null
    Assert-DemoCondition -Condition ((Get-ComposeServiceState 'redis') -ne 'running') -SuccessMessage 'Redis is stopped in the local Compose stack.' -FailureMessage 'Redis still appears to be running.'

    $fallback = Get-CustomerMenu $Fixture.OutletId
    $fallbackItem = Find-MenuItem $fallback $Fixture.ItemId
    $afterMetrics = Get-EffectiveMetrics
    Assert-DemoCondition -Condition (
        $null -ne $fallbackItem -and
        [decimal]$fallbackItem.price -eq [decimal]$baselineItem.price -and
        $fallbackItem.availability -eq $baselineItem.availability
    ) -SuccessMessage 'The customer API preserved the menu response while Redis was unavailable.' -FailureMessage 'The customer menu changed or could not be read during the Redis outage.'
    Assert-DemoCondition -Condition ($afterMetrics.cacheReadFailures -gt $beforeMetrics.cacheReadFailures) -SuccessMessage 'Runtime metrics recorded the Redis read failure, supporting PostgreSQL fallback evidence.' -FailureMessage 'The expected Redis read-failure metric did not increase.'

    Start-LocalService 'redis'
    Wait-ForCondition -Description 'Redis to be running again' -TimeoutSeconds 30 -Condition { (Get-ComposeServiceState 'redis') -eq 'running' } | Out-Null
    Add-DemoPass 'Redis was restored; the application can repopulate its disposable cache on later reads.'
}

function Invoke-KafkaScenario {
    param([Parameter(Mandatory)]$Fixture)

    Write-DemoHeading 'SCENARIO 2: KAFKA BROKER OUTAGE'
    Stop-LocalService 'kafka'
    Wait-ForCondition -Description 'Kafka to stop' -TimeoutSeconds 30 -Condition { (Get-ComposeServiceState 'kafka') -ne 'running' } | Out-Null
    Assert-DemoCondition -Condition ((Get-ComposeServiceState 'kafka') -ne 'running') -SuccessMessage 'Kafka is stopped before the Catalog write.' -FailureMessage 'Kafka still appears to be running.'

    $updated = Update-FixturePrice -Fixture $Fixture -Price 13
    $outboxRecord = Wait-ForCondition -Description 'durable pending outbox row' -TimeoutSeconds 30 -Condition {
        $candidate = Get-OutboxRecord -ItemId $Fixture.ItemId -Version $updated.version -OutletId $Fixture.OutletId
        if ($null -ne $candidate) { return $candidate }
        return $false
    }
    Assert-DemoCondition -Condition ($outboxRecord.Status -ne 'PUBLISHED') -SuccessMessage "Catalog committed the price change and retained outbox row $($outboxRecord.Id) as $($outboxRecord.Status) while Kafka was offline." -FailureMessage 'The outbox row was unexpectedly marked PUBLISHED while Kafka was stopped.'

    Start-LocalService 'kafka'
    Wait-ForCondition -Description 'Kafka to be running again' -TimeoutSeconds 60 -Condition { (Get-ComposeServiceState 'kafka') -eq 'running' } | Out-Null
    Wait-ForHealth "$catalogUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    Wait-ForHealth "$effectiveMenuUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds

    $published = Wait-ForCondition -Description 'outbox row to be published after Kafka recovery' -TimeoutSeconds $TimeoutSeconds -Condition {
        $candidate = Get-OutboxRecord -ItemId $Fixture.ItemId -Version $updated.version -OutletId $Fixture.OutletId
        if ($null -ne $candidate -and $candidate.Status -eq 'PUBLISHED') { return $candidate }
        return $false
    }
    Wait-ForFixtureMenu -OutletId $Fixture.OutletId -MenuItemId $Fixture.ItemId -ExpectedPrice 13 | Out-Null
    Add-DemoPass "Kafka recovery published outbox row $($published.Id), and the customer snapshot eventually reached EUR 13.00."
}

function Invoke-DuplicateScenario {
    param([Parameter(Mandatory)]$Fixture)

    Write-DemoHeading 'SCENARIO 3: DUPLICATE EVENT DELIVERY'
    $updated = Update-FixturePrice -Fixture $Fixture -Price 14
    Wait-ForFixtureMenu -OutletId $Fixture.OutletId -MenuItemId $Fixture.ItemId -ExpectedPrice 14 | Out-Null
    $payload = Wait-ForCondition -Description 'published event payload for duplicate-delivery check' -TimeoutSeconds $TimeoutSeconds -Condition {
        $value = Invoke-PostgresSql -Service 'catalog-postgres' -Sql "SELECT payload::text FROM outbox_event WHERE aggregate_id = $($Fixture.ItemId) AND aggregate_version = $($updated.version) AND kafka_key = '$($Fixture.OutletId)' AND status = 'PUBLISHED' ORDER BY id DESC LIMIT 1;"
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $value }
        return $false
    }
    $beforeMenu = Get-CustomerMenu $Fixture.OutletId
    $beforeMetrics = Get-EffectiveMetrics
    Publish-KafkaPayload -Payload $payload
    Wait-ForCondition -Description 'duplicate-event counter to increase' -TimeoutSeconds $TimeoutSeconds -Condition {
        (Get-EffectiveMetrics).duplicateEventsIgnored -gt $beforeMetrics.duplicateEventsIgnored
    } | Out-Null
    $afterMenu = Get-CustomerMenu $Fixture.OutletId
    Assert-DemoCondition -Condition ($afterMenu.snapshotVersion -eq $beforeMenu.snapshotVersion) -SuccessMessage 'The repeated real event was ignored without a second snapshot mutation.' -FailureMessage 'Duplicate delivery changed the effective-menu snapshot version.'
}

function Invoke-StaleScenario {
    param([Parameter(Mandatory)]$Fixture)

    Write-DemoHeading 'SCENARIO 4: STALE EVENT REJECTION'
    $updated = Update-FixturePrice -Fixture $Fixture -Price 15
    Wait-ForFixtureMenu -OutletId $Fixture.OutletId -MenuItemId $Fixture.ItemId -ExpectedPrice 15 | Out-Null
    $oldPayload = Invoke-PostgresSql -Service 'catalog-postgres' -Sql "SELECT payload::text FROM outbox_event WHERE aggregate_id = $($Fixture.ItemId) AND kafka_key = '$($Fixture.OutletId)' AND aggregate_version < $($updated.version) AND status = 'PUBLISHED' ORDER BY aggregate_version DESC, id DESC LIMIT 1;"
    if ([string]::IsNullOrWhiteSpace($oldPayload)) {
        throw 'Could not locate a previously published event to use as the controlled stale-event fixture.'
    }

    # Start with an actual older event. Only eventId changes so the consumer reaches
    # its version check rather than treating it as the already-seen original event.
    $controlledStalePayload = $oldPayload | ConvertFrom-Json
    $controlledStalePayload.eventId = [Guid]::NewGuid().ToString()
    $controlledStalePayload.originalEventId = ($oldPayload | ConvertFrom-Json).eventId
    $controlledStaleJson = $controlledStalePayload | ConvertTo-Json -Depth 30 -Compress

    $beforeMenu = Get-CustomerMenu $Fixture.OutletId
    $beforeMetrics = Get-EffectiveMetrics
    Publish-KafkaPayload -Payload $controlledStaleJson
    Wait-ForCondition -Description 'stale-event counter to increase' -TimeoutSeconds $TimeoutSeconds -Condition {
        (Get-EffectiveMetrics).staleEventsIgnored -gt $beforeMetrics.staleEventsIgnored
    } | Out-Null
    $afterMenu = Get-CustomerMenu $Fixture.OutletId
    $afterItem = Find-MenuItem $afterMenu $Fixture.ItemId
    Assert-DemoCondition -Condition (
        $afterMenu.snapshotVersion -eq $beforeMenu.snapshotVersion -and [decimal]$afterItem.price -eq 15
    ) -SuccessMessage 'A real older payload with a new delivery ID was rejected by aggregate version; the customer price remained EUR 15.00.' -FailureMessage 'The controlled stale event regressed the current customer snapshot.'
}

function Invoke-DatabaseScenario {
    param([Parameter(Mandatory)]$Fixture)

    Write-DemoHeading 'SCENARIO 5: EFFECTIVE MENU DATABASE OUTAGE'
    $before = Get-CustomerMenu $Fixture.OutletId
    Stop-LocalService 'effective-menu-postgres'
    Wait-ForCondition -Description 'Effective Menu PostgreSQL to stop' -TimeoutSeconds 30 -Condition { (Get-ComposeServiceState 'effective-menu-postgres') -ne 'running' } | Out-Null

    $liveness = (Invoke-DemoHttp -Method GET -Uri "$effectiveMenuUrl/actuator/health/liveness" -ExpectedStatus @(200)).Body
    $readiness = (Invoke-DemoHttp -Method GET -Uri "$effectiveMenuUrl/actuator/health/readiness" -ExpectedStatus @(200, 503)).Body
    Assert-DemoCondition -Condition ($liveness.status -eq 'UP') -SuccessMessage 'The Effective Menu process remains live while its database dependency is unavailable.' -FailureMessage 'Liveness did not remain UP during the database outage.'
    Assert-DemoCondition -Condition ($readiness.status -ne 'UP') -SuccessMessage "Readiness is $($readiness.status), correctly signalling that the service cannot safely serve from its read model." -FailureMessage 'Readiness unexpectedly remained UP while PostgreSQL was stopped.'

    Start-LocalService 'effective-menu-postgres'
    Wait-ForHealth "$effectiveMenuUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    $after = Get-CustomerMenu $Fixture.OutletId
    Assert-DemoCondition -Condition ($after.snapshotVersion -eq $before.snapshotVersion) -SuccessMessage 'After dependency recovery, the persisted read-model snapshot remains unchanged.' -FailureMessage 'The snapshot version changed unexpectedly during the database outage.'
}

function Should-RunScenario {
    param([string]$Name)
    return $Scenario -eq 'All' -or $Scenario -eq $Name
}

try {
    Assert-LocalComposeEnvironment
    Write-DemoHeading 'GLOBAL FOOD CATALOG | FAILURE AND RECOVERY DEMONSTRATION'
    Write-DemoText 'This script introduces controlled failures only in the local Docker Compose stack. It restores every dependency it stops, even when verification fails.' -Kind Warning
    Write-DemoText 'Do not terminate the process forcibly while a scenario is running; that can bypass its cleanup block.' -Kind Warning
    Pause-Demo

    Wait-ForHealth "$catalogUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    Wait-ForHealth "$effectiveMenuUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    $fixture = New-FailureFixture
    Add-DemoPass "Created isolated fixture: catalog item $($fixture.ItemId), outlet $($fixture.OutletId)."

    if (Should-RunScenario 'Redis') { Invoke-RedisScenario $fixture }
    if (Should-RunScenario 'Kafka') { Invoke-KafkaScenario $fixture }
    if (Should-RunScenario 'Duplicate') { Invoke-DuplicateScenario $fixture }
    if (Should-RunScenario 'Stale') { Invoke-StaleScenario $fixture }
    if (Should-RunScenario 'Database') { Invoke-DatabaseScenario $fixture }

    $summary = Get-DemoSummary
    Write-DemoHeading 'FAILURE AND RECOVERY DEMONSTRATION COMPLETE'
    Write-DemoText "Verified checks: $($summary.Passed) / $($summary.Total)" -Kind Success
    Write-DemoText 'Evidence includes public API responses, durable outbox state, Effective Menu metrics, customer snapshots, and Docker dependency state.' -Kind Plain
    exit 0
} catch {
    Add-DemoFailure $_.Exception.Message
    Write-DemoText "Demonstration stopped: $($_.Exception.Message)" -Kind Error
    Write-DemoText 'The cleanup block will now attempt to restore any local dependency that this script stopped.' -Kind Warning
    exit 1
} finally {
    Restore-LocalServices
}
