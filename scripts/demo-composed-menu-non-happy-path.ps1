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

function Invoke-BundleReplacementExpectingFailure {
    param(
        [Parameter(Mandatory)]$Fixture,
        [Parameter(Mandatory)]$Bundle,
        [Parameter(Mandatory)][long]$ExpectedVersion,
        [Parameter(Mandatory)][object[]]$Children,
        [Parameter(Mandatory)][int]$ExpectedStatus
    )

    $body = @{
        expectedVersion = $ExpectedVersion
        children = @($Children | ForEach-Object {
                @{
                    childMenuItemId = [long]$_.MenuItemId
                    quantity = [int]$_.Quantity
                    displayOrder = [int]$_.DisplayOrder
                }
            })
    }
    return Invoke-DemoHttp -Method PUT -Uri "$catalogUrl/api/v1/restaurant-chains/$($Fixture.ChainId)/menu-items/$($Bundle.id)/bundle-children" -ExpectedStatus @($ExpectedStatus) -Body $body
}

function Assert-TreeStillIntact {
    param(
        [Parameter(Mandatory)]$Fixture,
        [Parameter(Mandatory)]$Menu
    )

    $grandFeast = Find-ComposedTopLevelItem -Menu $Menu -MenuItemId $Fixture.Items.GrandFeast.id
    $familyBox = Find-ComposedDirectChild -Parent $grandFeast -MenuItemId $Fixture.Items.FamilyBox.id
    $burgerMeal = Find-ComposedDirectChild -Parent $familyBox -MenuItemId $Fixture.Items.BurgerMeal.id
    return (Test-ComposedDirectChildren -Parent $grandFeast -ExpectedIds @(
            $Fixture.Items.FamilyBox.id, $Fixture.Items.SideSalad.id, $Fixture.Items.ChickenWings.id
        )) -and
        (Test-ComposedDirectChildren -Parent $familyBox -ExpectedIds @(
            $Fixture.Items.BurgerMeal.id, $Fixture.Items.Brownie.id
        )) -and
        (Test-ComposedDirectChildren -Parent $burgerMeal -ExpectedIds @(
            $Fixture.Items.Burger.id, $Fixture.Items.Fries.id, $Fixture.Items.Coke.id
        ))
}

try {
    Assert-LocalComposeEnvironment

    Write-DemoHeading 'COMPOSED MENU | VALIDATION AND CASCADE DEMONSTRATION'
    Write-DemoText 'This demonstration submits unsafe nested-menu changes through public APIs and verifies that Catalog rejects them without corrupting the Effective Menu.' -Kind Plain
    Pause-Demo

    Wait-ForHealth "$catalogUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    Wait-ForHealth "$effectiveMenuUrl/actuator/health/readiness" -TimeoutSeconds $TimeoutSeconds
    $fixture = New-ComposedMenuFixture -CatalogUrl $catalogUrl -EffectiveMenuUrl $effectiveMenuUrl -TimeoutSeconds $TimeoutSeconds
    Add-DemoPass "Created an isolated three-hop composed menu for outlet $($fixture.OutletId)."

    Write-DemoHeading '1. REJECT A CIRCULAR COMPOSITION'
    $beforeComposition = Get-ComposedBundleComposition -Fixture $fixture -CatalogUrl $catalogUrl -Bundle $fixture.Items.BurgerMeal
    $cycleResponse = Invoke-BundleReplacementExpectingFailure -Fixture $fixture -Bundle $fixture.Items.BurgerMeal -ExpectedVersion $fixture.Items.BurgerMeal.version -ExpectedStatus 400 -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.Burger.id; Quantity = 1; DisplayOrder = 0 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.Fries.id; Quantity = 1; DisplayOrder = 1 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.Coke.id; Quantity = 1; DisplayOrder = 2 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.GrandFeast.id; Quantity = 1; DisplayOrder = 3 }
    )
    $afterComposition = Get-ComposedBundleComposition -Fixture $fixture -CatalogUrl $catalogUrl -Bundle $fixture.Items.BurgerMeal
    Assert-DemoCondition -Condition (
        $cycleResponse.Body.status -eq 400 -and
        $afterComposition.version -eq $beforeComposition.version -and
        @($afterComposition.children).Count -eq @($beforeComposition.children).Count
    ) -SuccessMessage 'Catalog rejected the cycle and left the Burger Meal relationship rows unchanged.' -FailureMessage 'A circular bundle request changed the stored Burger Meal composition.'
    Pause-Demo

    Write-DemoHeading '2. REJECT STRUCTURE DEEPER THAN THREE HOPS'
    $depthProbe = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $catalogUrl -BusinessCode 'DEPTH-PROBE' -Name 'Depth Probe' -Price 1 -Kind 'BUNDLE'
    $tooDeepResponse = Invoke-BundleReplacementExpectingFailure -Fixture $fixture -Bundle $depthProbe -ExpectedVersion $depthProbe.version -ExpectedStatus 400 -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.GrandFeast.id; Quantity = 1; DisplayOrder = 0 }
    )
    $depthProbeComposition = Get-ComposedBundleComposition -Fixture $fixture -CatalogUrl $catalogUrl -Bundle $depthProbe
    Assert-DemoCondition -Condition (
        $tooDeepResponse.Body.status -eq 400 -and @($depthProbeComposition.children).Count -eq 0
    ) -SuccessMessage 'Catalog rejected a fourth nesting hop before persisting the relationship.' -FailureMessage 'The depth-limit violation was not rejected safely.'
    Pause-Demo

    Write-DemoHeading '3. REJECT A STALE BUNDLE VERSION'
    $staleResponse = Invoke-BundleReplacementExpectingFailure -Fixture $fixture -Bundle $fixture.Items.BurgerMeal -ExpectedVersion ($fixture.Items.BurgerMeal.version - 1) -ExpectedStatus 409 -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.Burger.id; Quantity = 1; DisplayOrder = 0 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.Fries.id; Quantity = 1; DisplayOrder = 1 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.Coke.id; Quantity = 1; DisplayOrder = 2 }
    )
    Assert-DemoCondition -Condition ($staleResponse.Body.status -eq 409) -SuccessMessage 'Optimistic locking rejected the stale composition write.' -FailureMessage 'A stale bundle version was unexpectedly accepted.'
    Pause-Demo

    Write-DemoHeading '4. REJECT DUPLICATE CHILDREN AND INVALID OWNERSHIP'
    $duplicateResponse = Invoke-BundleReplacementExpectingFailure -Fixture $fixture -Bundle $fixture.Items.BurgerMeal -ExpectedVersion $fixture.Items.BurgerMeal.version -ExpectedStatus 400 -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.Burger.id; Quantity = 1; DisplayOrder = 0 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.Burger.id; Quantity = 1; DisplayOrder = 1 }
    )
    $localChild = (Invoke-DemoHttp -Method POST -Uri "$catalogUrl/api/v1/restaurant-chains/$($fixture.ChainId)/outlets/$($fixture.OutletId)/menu-items" -ExpectedStatus @(201) -Body @{
            businessCode = "LOCAL-ONLY-$($fixture.Suffix)"
            itemName = 'Outlet-only Dessert'
            itemPrice = 4
        }).Body
    $ownershipResponse = Invoke-BundleReplacementExpectingFailure -Fixture $fixture -Bundle $fixture.Items.GrandFeast -ExpectedVersion $fixture.Items.GrandFeast.version -ExpectedStatus 400 -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.FamilyBox.id; Quantity = 1; DisplayOrder = 0 },
        [pscustomobject]@{ MenuItemId = $localChild.id; Quantity = 1; DisplayOrder = 1 }
    )
    Assert-DemoCondition -Condition (
        $duplicateResponse.Body.status -eq 400 -and $ownershipResponse.Body.status -eq 400
    ) -SuccessMessage 'Catalog rejected both duplicate children and an outlet-local child in a shared bundle.' -FailureMessage 'An invalid child relationship was accepted.'
    Pause-Demo

    Write-DemoHeading '5. CASCADE REQUIRED-CHILD AVAILABILITY'
    Update-ComposedMenuItem -Fixture $fixture -CatalogUrl $catalogUrl -Item $fixture.Items.Burger -Change @{ availability = $false } | Out-Null
    $unavailableGrandFeast = Wait-ForCondition -Description 'unavailable Burger to make every required parent bundle unavailable' -TimeoutSeconds $TimeoutSeconds -Condition {
        $menu = Get-ComposedCustomerMenu -EffectiveMenuUrl $effectiveMenuUrl -OutletId $fixture.OutletId
        $grandFeast = Find-ComposedTopLevelItem -Menu $menu -MenuItemId $fixture.Items.GrandFeast.id
        if ($null -ne $grandFeast -and $grandFeast.visibility -eq $true -and $grandFeast.availability -eq $false) {
            return $grandFeast
        }
        return $false
    }
    Assert-DemoCondition -Condition ($unavailableGrandFeast.visibility -eq $true -and $unavailableGrandFeast.availability -eq $false) -SuccessMessage 'A required unavailable Burger kept Grand Feast visible but marked it unavailable.' -FailureMessage 'Required-child availability did not cascade to the root bundle.'

    Write-DemoHeading '6. CASCADE HIDDEN-CHILD VISIBILITY AND RECOVERY'
    Update-ComposedMenuItem -Fixture $fixture -CatalogUrl $catalogUrl -Item $fixture.Items.Burger -Change @{ status = 'HIDDEN' } | Out-Null
    Wait-ForCondition -Description 'hidden Burger to remove required parent bundles from the customer menu' -TimeoutSeconds $TimeoutSeconds -Condition {
        $menu = Get-ComposedCustomerMenu -EffectiveMenuUrl $effectiveMenuUrl -OutletId $fixture.OutletId
        return $null -eq (Find-ComposedTopLevelItem -Menu $menu -MenuItemId $fixture.Items.GrandFeast.id)
    } | Out-Null
    Add-DemoPass 'A required hidden Burger removed Grand Feast from the customer-facing menu.'

    Update-ComposedMenuItem -Fixture $fixture -CatalogUrl $catalogUrl -Item $fixture.Items.Burger -Change @{ status = 'ACTIVE' } | Out-Null
    Update-ComposedMenuItem -Fixture $fixture -CatalogUrl $catalogUrl -Item $fixture.Items.Burger -Change @{ availability = $true } | Out-Null
    $recoveredMenu = Wait-ForCondition -Description 'restored Burger to recover the composed customer tree' -TimeoutSeconds $TimeoutSeconds -Condition {
        $menu = Get-ComposedCustomerMenu -EffectiveMenuUrl $effectiveMenuUrl -OutletId $fixture.OutletId
        $grandFeast = Find-ComposedTopLevelItem -Menu $menu -MenuItemId $fixture.Items.GrandFeast.id
        if ($null -ne $grandFeast -and $grandFeast.visibility -eq $true -and $grandFeast.availability -eq $true -and (Assert-TreeStillIntact -Fixture $fixture -Menu $menu)) {
            return $menu
        }
        return $false
    }
    Assert-DemoCondition -Condition (Assert-TreeStillIntact -Fixture $fixture -Menu $recoveredMenu) -SuccessMessage 'After recovery, the original nested tree returned without accepting any invalid request.' -FailureMessage 'The customer tree did not recover after restoring the required child.'

    Write-DemoHeading '7. APPLY THE TERMINAL ARCHIVE RULE'
    Update-ComposedMenuItem -Fixture $fixture -CatalogUrl $catalogUrl -Item $fixture.Items.SideSalad -Change @{ status = 'ARCHIVED' } | Out-Null
    Wait-ForCondition -Description 'archived required child to remove Grand Feast from the customer menu' -TimeoutSeconds $TimeoutSeconds -Condition {
        $menu = Get-ComposedCustomerMenu -EffectiveMenuUrl $effectiveMenuUrl -OutletId $fixture.OutletId
        return $null -eq (Find-ComposedTopLevelItem -Menu $menu -MenuItemId $fixture.Items.GrandFeast.id)
    } | Out-Null
    Add-DemoPass 'Archiving a required Side Salad removed Grand Feast; archived items cannot be reactivated by this domain model.'

    $summary = Get-DemoSummary
    Write-DemoHeading 'COMPOSED MENU VALIDATION COMPLETE'
    Write-DemoText "Verified checks: $($summary.Passed) / $($summary.Total)" -Kind Success
    Write-DemoText 'What was proved: graph safety, depth limits, optimistic locking, ownership rules, and parent-bundle eligibility cascades.' -Kind Plain
    exit 0
} catch {
    Add-DemoFailure $_.Exception.Message
    Write-DemoText "Demonstration stopped: $($_.Exception.Message)" -Kind Error
    Write-DemoText 'No Docker dependency was stopped and no existing data was deleted.' -Kind Warning
    exit 1
}
