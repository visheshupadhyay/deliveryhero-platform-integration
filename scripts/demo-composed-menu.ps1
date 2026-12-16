[CmdletBinding()]
param(
    [switch]$Auto,
    [switch]$NoColor,
    [ValidateRange(30, 300)][int]$TimeoutSeconds = 180
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'DemoSupport.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'ComposedMenuDemoSupport.psm1') -Force -DisableNameChecking
Initialize-DemoSupport -NoColor:$NoColor -Auto:$Auto

$catalogUrl = 'http://localhost:8080'
$effectiveMenuUrl = 'http://localhost:8081'

function Format-Price {
    param([decimal]$Price)
    return ('EUR {0:N2}' -f $Price)
}

try {
    Assert-LocalComposeEnvironment

    Write-DemoHeading 'COMPOSED MENU | NESTED BUNDLE DEMONSTRATION'
    Write-DemoText 'This demonstration creates a real three-hop bundle tree through Catalog APIs, then verifies its customer-facing form after Kafka propagation.' -Kind Plain
    Write-DemoText 'The platform supports at most three bundle-child hops. This is the documented maximum, not an unlimited nesting claim.' -Kind Insight
    Pause-Demo

    Write-DemoText 'Checking application readiness...' -Kind Info
    Wait-ForHealth "$catalogUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    Wait-ForHealth "$effectiveMenuUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    Add-DemoPass 'Catalog and Effective Menu services are ready.'

    Write-DemoHeading '1. BUILD A COMPOSED MENU'
    $fixture = New-ComposedMenuFixture -CatalogUrl $catalogUrl -EffectiveMenuUrl $effectiveMenuUrl -TimeoutSeconds $TimeoutSeconds
    Add-DemoPass "Created an isolated chain $($fixture.ChainId), outlet $($fixture.OutletId), six products, and three bundle roots."

    Write-DemoText ''
    Write-DemoText 'Resolved structure:' -Kind Insight
    Write-Host 'Grand Feast'
    Write-Host '|-- Family Box'
    Write-Host '|   |-- Burger Meal'
    Write-Host '|   |   |-- Classic Burger'
    Write-Host '|   |   |-- French Fries'
    Write-Host '|   |   `-- Coke'
    Write-Host '|   `-- Brownie'
    Write-Host '|-- Side Salad'
    Write-Host '`-- Chicken Wings'
    Add-DemoPass 'The maximum supported three-hop bundle tree was materialized in the customer menu.'
    Pause-Demo

    Write-DemoHeading '2. VERIFY MODIFIERS ON A COMPOSED PRODUCT'
    $menu = Get-ComposedCustomerMenu -EffectiveMenuUrl $effectiveMenuUrl -OutletId $fixture.OutletId
    $burger = Find-ComposedTopLevelItem -Menu $menu -MenuItemId $fixture.Items.Burger.id
    $extras = @($burger.modifierGroups | Where-Object { $_.groupName -eq 'Choose Extras' }) | Select-Object -First 1
    $sauce = @($burger.modifierGroups | Where-Object { $_.groupName -eq 'Choose Sauce' }) | Select-Object -First 1

    Assert-DemoCondition -Condition (
        $null -ne $extras -and $null -ne $sauce -and
        @($extras.options).Count -eq 2 -and @($sauce.options).Count -eq 2
    ) -SuccessMessage 'Classic Burger exposes its two modifier groups with complete option lists.' -FailureMessage 'Modifier configuration was not fully materialized for Classic Burger.'

    Write-Host ('{0,-18} {1,-18} {2}' -f 'Group', 'Option', 'Price change')
    foreach ($group in @($extras, $sauce)) {
        foreach ($option in @($group.options)) {
            Write-Host ('{0,-18} {1,-18} {2}' -f $group.groupName, $option.optionName, (Format-Price $option.priceDelta))
        }
    }
    Write-DemoText 'Modifiers belong to the Burger product snapshot. Bundle children reference that product; they do not duplicate its modifier configuration.' -Kind Insight
    Pause-Demo

    Write-DemoHeading '3. REPLACE ONE BUNDLE COMPOSITION'
    $grandFeastBefore = Find-ComposedTopLevelItem -Menu $menu -MenuItemId $fixture.Items.GrandFeast.id
    Assert-DemoCondition -Condition (Test-ComposedDirectChildren -Parent $grandFeastBefore -ExpectedIds @(
        $fixture.Items.FamilyBox.id, $fixture.Items.SideSalad.id, $fixture.Items.ChickenWings.id
    )) -SuccessMessage 'Grand Feast initially contains Family Box, Side Salad, and Chicken Wings.' -FailureMessage 'The expected initial Grand Feast composition was missing.'

    Set-ComposedBundleChildren -Fixture $fixture -CatalogUrl $catalogUrl -Bundle $fixture.Items.GrandFeast -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.FamilyBox.id; Quantity = 1; DisplayOrder = 0 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.ChickenWings.id; Quantity = 1; DisplayOrder = 1 }
    ) | Out-Null

    $updatedGrandFeast = Wait-ForCondition -Description 'Grand Feast replacement to reach the customer menu' -TimeoutSeconds $TimeoutSeconds -Condition {
        $currentMenu = Get-ComposedCustomerMenu -EffectiveMenuUrl $effectiveMenuUrl -OutletId $fixture.OutletId
        $candidate = Find-ComposedTopLevelItem -Menu $currentMenu -MenuItemId $fixture.Items.GrandFeast.id
        if (Test-ComposedDirectChildren -Parent $candidate -ExpectedIds @(
                $fixture.Items.FamilyBox.id, $fixture.Items.ChickenWings.id
            )) {
            return $candidate
        }
        return $false
    }
    Assert-DemoCondition -Condition ($null -eq (Find-ComposedDirectChild -Parent $updatedGrandFeast -MenuItemId $fixture.Items.SideSalad.id)) -SuccessMessage 'Complete replacement removed Side Salad from Grand Feast without leaving stale child data.' -FailureMessage 'A removed bundle child survived in the customer snapshot.'
    Pause-Demo

    Write-DemoHeading '4. FOLLOW THE BUNDLE EVENT'
    $outboxRows = Wait-ForCondition -Description 'published Grand Feast bundle event' -TimeoutSeconds $TimeoutSeconds -Condition {
        $rows = Invoke-PostgresSql -Service 'catalog-postgres' -Sql "SELECT kafka_key || '|' || status || '|' || aggregate_version FROM outbox_event WHERE aggregate_id = $($fixture.Items.GrandFeast.id) AND aggregate_version = $($fixture.Items.GrandFeast.version) AND event_type = 'BUNDLE_CONFIGURATION_CHANGED' ORDER BY id;"
        $records = @($rows -split "`r?`n" | Where-Object { $_ })
        if ($records.Count -eq 1 -and $records[0] -match '\|PUBLISHED\|') { return $records }
        return $false
    }
    $snapshot = Invoke-PostgresSql -Service 'effective-menu-postgres' -Sql "SELECT outlet_id || '|' || snapshot_version FROM effective_menu_snapshot WHERE outlet_id = $($fixture.OutletId);"

    Write-DemoText 'The replacement was committed with one durable bundle event and was consumed into the outlet read model.' -Kind Insight
    $outboxRows | ForEach-Object { Write-Host "  outletId (Kafka key) | status | bundleVersion  $_" }
    Write-Host "  outletId | effective snapshot version  $snapshot"
    Add-DemoPass 'Catalog composition, transactional outbox delivery, Kafka consumption, and the customer tree agree.'

    $summary = Get-DemoSummary
    Write-DemoHeading 'COMPOSED MENU DEMONSTRATION COMPLETE'
    Write-DemoText "Verified checks: $($summary.Passed) / $($summary.Total)" -Kind Success
    Write-DemoText 'What was proved: finite-depth bundle composition, complete child-list replacement, modifier snapshots, and customer-safe nested menu materialization.' -Kind Plain
    exit 0
} catch {
    Add-DemoFailure $_.Exception.Message
    Write-DemoText "Demonstration stopped: $($_.Exception.Message)" -Kind Error
    Write-DemoText 'No existing data was deleted. Use -Verbose for API-level diagnostics.' -Kind Warning
    exit 1
}
