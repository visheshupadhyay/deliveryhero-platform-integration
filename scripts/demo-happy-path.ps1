[CmdletBinding()]
param(
    [switch]$Auto,
    [switch]$NoColor,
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
    param(
        [Parameter(Mandatory)]$Menu,
        [Parameter(Mandatory)][long]$MenuItemId
    )

    return @($Menu.effectiveMenu.items | Where-Object { [long]$_.id -eq $MenuItemId }) | Select-Object -First 1
}

function Wait-ForOutletMenu {
    param([long]$OutletId, [int]$MinimumItemCount)

    return Wait-ForCondition -Description "initial menu snapshot for outlet $OutletId" -TimeoutSeconds $TimeoutSeconds -Condition {
        try {
            $menu = Get-CustomerMenu $OutletId
            if (@($menu.effectiveMenu.items).Count -ge $MinimumItemCount) { return $menu }
        } catch {
            # The snapshot appears asynchronously after the onboarding event.
        }
        return $false
    }
}

function Wait-ForMenuItem {
    param(
        [long]$OutletId,
        [long]$MenuItemId,
        [scriptblock]$Matches,
        [string]$Description
    )

    return Wait-ForCondition -Description $Description -TimeoutSeconds $TimeoutSeconds -Condition {
        $item = Find-MenuItem -Menu (Get-CustomerMenu $OutletId) -MenuItemId $MenuItemId
        if ($null -ne $item -and (& $Matches $item)) { return $item }
        return $false
    }
}

function Format-Price {
    param($Price)
    return ('EUR {0:N2}' -f [decimal]$Price)
}

try {
    Assert-LocalComposeEnvironment

    Write-DemoHeading 'GLOBAL FOOD CATALOG | END-TO-END BUSINESS DEMONSTRATION'
    Write-DemoText 'This demonstration uses the public Catalog and customer APIs. It creates isolated data for this run and verifies asynchronous propagation with bounded polling.' -Kind Plain
    Pause-Demo

    Write-DemoText 'Checking that both application services are ready...' -Kind Info
    Wait-ForHealth "$catalogUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    Wait-ForHealth "$effectiveMenuUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    Add-DemoPass 'Catalog and Effective Menu readiness checks are UP.'

    $suffix = [Guid]::NewGuid().ToString('N').Substring(0, 8).ToUpperInvariant()
    $chainCode = "DEMO-$suffix"

    Write-DemoHeading '1. CREATE THE SHARED CATALOG'
    $chain = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains" -ExpectedStatus @(201) -Body @{
            businessCode = $chainCode
            displayName  = "Demonstration Burger Chain $suffix"
        }).Body
    Add-DemoPass "Restaurant chain created with real ID $($chain.id)."

    $menuGroup = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-groups" -ExpectedStatus @(201) -Body @{
            displayName = 'Core menu'
        }).Body
    $menuGroup = (Invoke-DemoHttp -Method PATCH -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-groups/$($menuGroup.id)" -Body @{
            version = $menuGroup.version
            status  = 'ACTIVE'
        }).Body
    Add-DemoPass "Shared menu group $($menuGroup.id) is ACTIVE."

    function New-ActiveSharedItem {
        param([string]$BusinessCode, [string]$Name, [decimal]$Price)

        $created = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-items" -ExpectedStatus @(201) -Body @{
                businessCode = "$BusinessCode-$suffix"
                itemName     = $Name
                itemPrice    = $Price
                menuGroupId  = $menuGroup.id
            }).Body

        return (Invoke-DemoHttp -Method PATCH -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-items/$($created.id)" -Body @{
                expectedVersion = $created.version
                status          = 'ACTIVE'
            }).Body
    }

    $burger = New-ActiveSharedItem -BusinessCode 'CLASSIC-BURGER' -Name 'Classic Burger' -Price 10
    $fries = New-ActiveSharedItem -BusinessCode 'FRENCH-FRIES' -Name 'French Fries' -Price 4
    $coke = New-ActiveSharedItem -BusinessCode 'COKE' -Name 'Coke' -Price 3

    Write-DemoText ''
    Write-DemoText 'Authoritative shared menu:' -Kind Insight
    Write-Host ('{0,-22} {1,12}' -f 'Item', 'Base price')
    Write-Host ('{0,-22} {1,12}' -f $burger.itemName, (Format-Price $burger.itemPrice))
    Write-Host ('{0,-22} {1,12}' -f $fries.itemName, (Format-Price $fries.itemPrice))
    Write-Host ('{0,-22} {1,12}' -f $coke.itemName, (Format-Price $coke.itemPrice))
    Add-DemoPass 'Three active shared items were created through Catalog HTTP APIs.'
    Pause-Demo

    Write-DemoHeading '2. ONBOARD THREE OUTLETS'
    function New-ActiveOutlet {
        param([string]$Name, [string]$Code)

        $draft = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/outlets" -ExpectedStatus @(201) -Body @{
                displayName = $Name
                outletCode  = "$Code-$suffix"
                currencyCode = 'EUR'
                timezone     = 'Europe/Berlin'
                menuGroupId  = $menuGroup.id
            }).Body

        return (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/outlets/$($draft.id)/activation" -Body @{
                expectedVersion = $draft.version
            }).Body
    }

    $downtown = New-ActiveOutlet -Name 'Downtown' -Code 'DOWNTOWN'
    $airport = New-ActiveOutlet -Name 'Airport' -Code 'AIRPORT'
    $riverside = New-ActiveOutlet -Name 'Riverside' -Code 'RIVERSIDE'

    foreach ($outlet in @($downtown, $airport, $riverside)) {
        Wait-ForOutletMenu -OutletId $outlet.id -MinimumItemCount 3 | Out-Null
        Add-DemoPass "Outlet $($outlet.id) was initialized from its complete onboarding event."
    }
    Pause-Demo

    Write-DemoHeading '3. APPLY OUTLET-SPECIFIC RULES'
    $airportOverride = (Invoke-DemoHttp -Method PUT -Uri "$catalogUrl/api/v1/outlets/$($airport.id)/menu-items/$($burger.id)/override" -Body @{
            expectedMenuItemVersion = $burger.version
            price = 11
        }).Body
    $burger = [pscustomobject]@{ id = $burger.id; version = $airportOverride.menuItemVersion; itemName = $burger.itemName; itemPrice = $burger.itemPrice }

    $riversideOverride = (Invoke-DemoHttp -Method PUT -Uri "$catalogUrl/api/v1/outlets/$($riverside.id)/menu-items/$($coke.id)/override" -Body @{
            expectedMenuItemVersion = $coke.version
            availability = $false
        }).Body
    $coke = [pscustomobject]@{ id = $coke.id; version = $riversideOverride.menuItemVersion; itemName = $coke.itemName; itemPrice = $coke.itemPrice }

    $downtownBurger = Wait-ForMenuItem $downtown.id $burger.id { param($item) [decimal]$item.price -eq 10 } 'Downtown Burger inherited price EUR 10.00'
    $airportBurger = Wait-ForMenuItem $airport.id $burger.id { param($item) [decimal]$item.price -eq 11 } 'Airport Burger local price EUR 11.00'
    $riversideBurger = Wait-ForMenuItem $riverside.id $burger.id { param($item) [decimal]$item.price -eq 10 } 'Riverside Burger inherited price EUR 10.00'
    $riversideCoke = Wait-ForMenuItem $riverside.id $coke.id { param($item) $item.availability -eq $false } 'Riverside Coke local unavailability'

    Write-Host ('{0,-14} {1,-20} {2}' -f 'Outlet', 'Classic Burger', 'Coke')
    Write-Host ('{0,-14} {1,-20} {2}' -f 'Downtown', (Format-Price $downtownBurger.price), 'Available')
    Write-Host ('{0,-14} {1,-20} {2}' -f 'Airport', (Format-Price $airportBurger.price), 'Available')
    Write-Host ('{0,-14} {1,-20} {2}' -f 'Riverside', (Format-Price $riversideBurger.price), 'Unavailable')
    Add-DemoPass 'Local price and availability overrides are visible in the customer menus.'
    Pause-Demo

    Write-DemoHeading '4. CHANGE THE SHARED BURGER PRICE'
    $before = [ordered]@{
        Downtown = [decimal]$downtownBurger.price
        Airport = [decimal]$airportBurger.price
        Riverside = [decimal]$riversideBurger.price
    }

    $updatedBurger = (Invoke-DemoHttp -Method PATCH -Uri "$catalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-items/$($burger.id)" -Body @{
            expectedVersion = $burger.version
            price = 12
        }).Body

    $downtownBurger = Wait-ForMenuItem $downtown.id $burger.id { param($item) [decimal]$item.price -eq 12 } 'Downtown inherited the shared EUR 12.00 price'
    $airportBurger = Wait-ForMenuItem $airport.id $burger.id { param($item) [decimal]$item.price -eq 11 } 'Airport retained its EUR 11.00 local override'
    $riversideBurger = Wait-ForMenuItem $riverside.id $burger.id { param($item) [decimal]$item.price -eq 12 } 'Riverside inherited the shared EUR 12.00 price'
    $riversideCoke = Wait-ForMenuItem $riverside.id $coke.id { param($item) $item.availability -eq $false } 'Riverside Coke remained unavailable'

    Write-Host ('{0,-14} {1,-14} {2,-14} {3}' -f 'Outlet', 'Before', 'After', 'Observed rule')
    Write-Host ('{0,-14} {1,-14} {2,-14} {3}' -f 'Downtown', (Format-Price $before.Downtown), (Format-Price $downtownBurger.price), 'inherits base price')
    Write-Host ('{0,-14} {1,-14} {2,-14} {3}' -f 'Airport', (Format-Price $before.Airport), (Format-Price $airportBurger.price), 'preserves local override')
    Write-Host ('{0,-14} {1,-14} {2,-14} {3}' -f 'Riverside', (Format-Price $before.Riverside), (Format-Price $riversideBurger.price), 'inherits base price')
    Add-DemoPass "Shared item update completed at Catalog version $($updatedBurger.version) without overwriting outlet-specific state."
    Pause-Demo

    Write-DemoHeading '5. OBSERVE THE DISTRIBUTED CHANGE'
    $outboxRows = Wait-ForCondition -Description 'published Burger outbox records for every active outlet' -TimeoutSeconds $TimeoutSeconds -Condition {
        # `outlet_id` is a legacy nullable database column. The delivery contract
        # stores the target outlet in `kafka_key`, so each outlet's events stay in
        # the same Kafka partition and retain their relative order.
        $rows = Invoke-PostgresSql -Service 'catalog-postgres' -Sql "SELECT kafka_key || '|' || status || '|' || aggregate_version FROM outbox_event WHERE aggregate_id = $($burger.id) AND aggregate_version = $($updatedBurger.version) ORDER BY CAST(kafka_key AS BIGINT);"
        $records = @($rows -split "`r?`n" | Where-Object { $_ })
        if ($records.Count -eq 3 -and @($records | Where-Object { $_ -notmatch '\|PUBLISHED\|' }).Count -eq 0) { return $records }
        return $false
    }
    $processedCount = Invoke-PostgresSql -Service 'effective-menu-postgres' -Sql "SELECT COUNT(*) FROM processed_event;"
    $snapshotVersions = Invoke-PostgresSql -Service 'effective-menu-postgres' -Sql "SELECT outlet_id || '|' || snapshot_version FROM effective_menu_snapshot WHERE outlet_id IN ($($downtown.id), $($airport.id), $($riverside.id)) ORDER BY outlet_id;"

    Write-DemoText 'Catalog write and outbox rows: committed and marked PUBLISHED after Kafka broker acknowledgement.' -Kind Insight
    $outboxRows | ForEach-Object { Write-Host "  outletId (Kafka key) | status | itemVersion  $_" }
    Write-DemoText "Effective Menu evidence: $processedCount processed-event ledger row(s); outlet snapshot versions:" -Kind Insight
    ($snapshotVersions -split "`r?`n") | ForEach-Object { Write-Host "  outletId | snapshotVersion  $_" }
    Add-DemoPass 'The customer API reflects the asynchronously materialized results.'

    $summary = Get-DemoSummary
    Write-DemoHeading 'DEMONSTRATION COMPLETE'
    Write-DemoText "Verified checks: $($summary.Passed) / $($summary.Total)" -Kind Success
    Write-DemoText 'What was proved: shared catalog ownership, outlet onboarding, sparse overrides, versioned events, transactional outbox delivery, and customer-facing effective menus.' -Kind Plain
    exit 0
} catch {
    Add-DemoFailure $_.Exception.Message
    Write-DemoText "Demonstration stopped: $($_.Exception.Message)" -Kind Error
    Write-DemoText 'Use -Verbose for HTTP details. Existing data was not deleted.' -Kind Warning
    exit 1
}
