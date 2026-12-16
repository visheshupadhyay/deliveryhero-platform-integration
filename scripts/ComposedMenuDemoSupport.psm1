Set-StrictMode -Version Latest

<##
Shared fixture and inspection helpers for the composed-menu demonstrations.

The fixture deliberately reaches the Catalog service's supported maximum depth:

Grand Feast -> Family Box -> Burger Meal -> product

That is three bundle-child hops. It is not presented as unlimited nesting.
##>

function Get-ComposedCustomerMenu {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$EffectiveMenuUrl,
        [Parameter(Mandatory)][long]$OutletId
    )

    return (Invoke-DemoHttp -Method GET -Uri "$EffectiveMenuUrl/api/v1/outlets/$OutletId/menu").Body
}

function Find-ComposedTopLevelItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Menu,
        [Parameter(Mandatory)][long]$MenuItemId
    )

    return @($Menu.effectiveMenu.items | Where-Object { [long]$_.id -eq $MenuItemId }) | Select-Object -First 1
}

function Find-ComposedDirectChild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Parent,
        [Parameter(Mandatory)][long]$MenuItemId
    )

    if ($null -eq $Parent -or $null -eq $Parent.bundleChildren) {
        return $null
    }
    return @($Parent.bundleChildren | Where-Object { [long]$_.id -eq $MenuItemId }) | Select-Object -First 1
}

function Test-ComposedDirectChildren {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Parent,
        [Parameter(Mandatory)][long[]]$ExpectedIds
    )

    if ($null -eq $Parent -or $null -eq $Parent.bundleChildren) {
        return $false
    }

    $actualIds = @($Parent.bundleChildren | ForEach-Object { [long]$_.id })
    if ($actualIds.Count -ne $ExpectedIds.Count) {
        return $false
    }
    for ($index = 0; $index -lt $ExpectedIds.Count; $index++) {
        if ($actualIds[$index] -ne $ExpectedIds[$index]) {
            return $false
        }
    }
    return $true
}

function Wait-ForComposedMenuTree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Fixture,
        [Parameter(Mandatory)][string]$EffectiveMenuUrl,
        [int]$TimeoutSeconds = 120
    )

    return Wait-ForCondition -Description 'three-hop composed customer menu tree' -TimeoutSeconds $TimeoutSeconds -Condition {
        try {
            $menu = Get-ComposedCustomerMenu -EffectiveMenuUrl $EffectiveMenuUrl -OutletId $Fixture.OutletId
            $grandFeast = Find-ComposedTopLevelItem -Menu $menu -MenuItemId $Fixture.Items.GrandFeast.id
            $familyBox = Find-ComposedDirectChild -Parent $grandFeast -MenuItemId $Fixture.Items.FamilyBox.id
            $burgerMeal = Find-ComposedDirectChild -Parent $familyBox -MenuItemId $Fixture.Items.BurgerMeal.id
            $burger = Find-ComposedTopLevelItem -Menu $menu -MenuItemId $Fixture.Items.Burger.id

            $treeIsComplete =
                (Test-ComposedDirectChildren -Parent $grandFeast -ExpectedIds @(
                    $Fixture.Items.FamilyBox.id, $Fixture.Items.SideSalad.id, $Fixture.Items.ChickenWings.id
                )) -and
                (Test-ComposedDirectChildren -Parent $familyBox -ExpectedIds @(
                    $Fixture.Items.BurgerMeal.id, $Fixture.Items.Brownie.id
                )) -and
                (Test-ComposedDirectChildren -Parent $burgerMeal -ExpectedIds @(
                    $Fixture.Items.Burger.id, $Fixture.Items.Fries.id, $Fixture.Items.Coke.id
                ))

            $modifierGroups = @($burger.modifierGroups)
            if ($treeIsComplete -and $modifierGroups.Count -eq 2) {
                return $menu
            }
        } catch {
            # Kafka propagation is asynchronous; the polling helper reports a
            # useful timeout if the fully materialized tree never arrives.
        }
        return $false
    }
}

function New-ActiveComposedSharedItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Fixture,
        [Parameter(Mandatory)][string]$CatalogUrl,
        [Parameter(Mandatory)][string]$BusinessCode,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][decimal]$Price,
        [ValidateSet('PRODUCT', 'BUNDLE')][string]$Kind = 'PRODUCT'
    )

    $body = [ordered]@{
        businessCode = "$BusinessCode-$($Fixture.Suffix)"
        itemName     = $Name
        itemPrice    = $Price
        menuGroupId  = $Fixture.MenuGroupId
    }
    if ($Kind -eq 'BUNDLE') {
        $body.menuItemKind = 'BUNDLE'
    }

    $created = (Invoke-DemoHttp -Method POST -Uri "$CatalogUrl/api/v1/restaurant-chains/$($Fixture.ChainId)/menu-items" -ExpectedStatus @(201) -Body $body).Body
    return (Invoke-DemoHttp -Method PATCH -Uri "$CatalogUrl/api/v1/restaurant-chains/$($Fixture.ChainId)/menu-items/$($created.id)" -Body @{
            expectedVersion = $created.version
            status = 'ACTIVE'
        }).Body
}

function Set-ComposedBundleChildren {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Fixture,
        [Parameter(Mandatory)][string]$CatalogUrl,
        [Parameter(Mandatory)]$Bundle,
        [Parameter(Mandatory)][object[]]$Children
    )

    $body = @{
        expectedVersion = [long]$Bundle.version
        children = @($Children | ForEach-Object {
                @{
                    childMenuItemId = [long]$_.MenuItemId
                    quantity = [int]$_.Quantity
                    displayOrder = [int]$_.DisplayOrder
                }
            })
    }
    $response = (Invoke-DemoHttp -Method PUT -Uri "$CatalogUrl/api/v1/restaurant-chains/$($Fixture.ChainId)/menu-items/$($Bundle.id)/bundle-children" -Body $body).Body
    $Bundle.version = [long]$response.version
    return $response
}

function Update-ComposedMenuItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Fixture,
        [Parameter(Mandatory)][string]$CatalogUrl,
        [Parameter(Mandatory)]$Item,
        [Parameter(Mandatory)][hashtable]$Change
    )

    $body = @{
        expectedVersion = [long]$Item.version
    }
    foreach ($key in $Change.Keys) {
        $body[$key] = $Change[$key]
    }
    $updated = (Invoke-DemoHttp -Method PATCH -Uri "$CatalogUrl/api/v1/restaurant-chains/$($Fixture.ChainId)/menu-items/$($Item.id)" -Body $body).Body
    $Item.version = [long]$updated.version
    return $updated
}

function Get-ComposedBundleComposition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Fixture,
        [Parameter(Mandatory)][string]$CatalogUrl,
        [Parameter(Mandatory)]$Bundle
    )

    return (Invoke-DemoHttp -Method GET -Uri "$CatalogUrl/api/v1/restaurant-chains/$($Fixture.ChainId)/menu-items/$($Bundle.id)/bundle-children").Body
}

function New-ComposedMenuFixture {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$CatalogUrl,
        [Parameter(Mandatory)][string]$EffectiveMenuUrl,
        [int]$TimeoutSeconds = 120
    )

    $suffix = [Guid]::NewGuid().ToString('N').Substring(0, 8).ToUpperInvariant()
    $chain = (Invoke-DemoHttp -Method POST -Uri "$CatalogUrl/api/v1/restaurant-chains" -ExpectedStatus @(201) -Body @{
            businessCode = "COMPOSED-$suffix"
            displayName = "Composed menu demonstration $suffix"
        }).Body
    $menuGroup = (Invoke-DemoHttp -Method POST -Uri "$CatalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-groups" -ExpectedStatus @(201) -Body @{
            displayName = 'Composed menu'
        }).Body
    $menuGroup = (Invoke-DemoHttp -Method PATCH -Uri "$CatalogUrl/api/v1/restaurant-chains/$($chain.id)/menu-groups/$($menuGroup.id)" -Body @{
            version = $menuGroup.version
            status = 'ACTIVE'
        }).Body

    $fixture = [pscustomobject]@{
        Suffix = $suffix
        ChainId = [long]$chain.id
        MenuGroupId = [long]$menuGroup.id
        OutletId = $null
        Items = [ordered]@{}
    }

    $fixture.Items.Burger = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'CLASSIC-BURGER' -Name 'Classic Burger' -Price 10
    $fixture.Items.Fries = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'FRENCH-FRIES' -Name 'French Fries' -Price 4
    $fixture.Items.Coke = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'COKE' -Name 'Coke' -Price 3
    $fixture.Items.Brownie = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'BROWNIE' -Name 'Brownie' -Price 5
    $fixture.Items.SideSalad = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'SIDE-SALAD' -Name 'Side Salad' -Price 5
    $fixture.Items.ChickenWings = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'CHICKEN-WINGS' -Name 'Chicken Wings' -Price 8
    $fixture.Items.BurgerMeal = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'BURGER-MEAL' -Name 'Burger Meal' -Price 15 -Kind 'BUNDLE'
    $fixture.Items.FamilyBox = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'FAMILY-BOX' -Name 'Family Box' -Price 32 -Kind 'BUNDLE'
    $fixture.Items.GrandFeast = New-ActiveComposedSharedItem -Fixture $fixture -CatalogUrl $CatalogUrl -BusinessCode 'GRAND-FEAST' -Name 'Grand Feast' -Price 55 -Kind 'BUNDLE'

    $outlet = (Invoke-DemoHttp -Method POST -Uri "$CatalogUrl/api/v1/restaurant-chains/$($fixture.ChainId)/outlets" -ExpectedStatus @(201) -Body @{
            displayName = 'Composed Menu Outlet'
            outletCode = "COMPOSED-OUTLET-$suffix"
            currencyCode = 'EUR'
            timezone = 'Europe/Berlin'
            menuGroupId = $fixture.MenuGroupId
        }).Body
    $outlet = (Invoke-DemoHttp -Method POST -Uri "$CatalogUrl/api/v1/outlets/$($outlet.id)/activation" -Body @{
            expectedVersion = $outlet.version
        }).Body
    $fixture.OutletId = [long]$outlet.id

    Wait-ForCondition -Description 'initial composed-menu outlet snapshot' -TimeoutSeconds $TimeoutSeconds -Condition {
        try {
            $menu = Get-ComposedCustomerMenu -EffectiveMenuUrl $EffectiveMenuUrl -OutletId $fixture.OutletId
            return @($menu.effectiveMenu.items).Count -ge 9
        } catch {
            return $false
        }
    } | Out-Null

    $modifierResult = (Invoke-DemoHttp -Method PUT -Uri "$CatalogUrl/api/v1/restaurant-chains/$($fixture.ChainId)/menu-items/$($fixture.Items.Burger.id)/modifier-configuration" -Body @{
            expectedVersion = $fixture.Items.Burger.version
            groups = @(
                @{
                    groupName = 'Choose Extras'
                    minimumSelections = 0
                    maximumSelections = 2
                    displayOrder = 0
                    options = @(
                        @{ optionName = 'Extra Cheese'; priceDelta = 1; displayOrder = 0 },
                        @{ optionName = 'Bacon'; priceDelta = 2; displayOrder = 1 }
                    )
                },
                @{
                    groupName = 'Choose Sauce'
                    minimumSelections = 1
                    maximumSelections = 1
                    displayOrder = 1
                    options = @(
                        @{ optionName = 'BBQ'; priceDelta = 0; displayOrder = 0 },
                        @{ optionName = 'Garlic Mayo'; priceDelta = 0.5; displayOrder = 1 }
                    )
                }
            )
        }).Body
    $fixture.Items.Burger.version = [long]$modifierResult.version

    Set-ComposedBundleChildren -Fixture $fixture -CatalogUrl $CatalogUrl -Bundle $fixture.Items.BurgerMeal -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.Burger.id; Quantity = 1; DisplayOrder = 0 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.Fries.id; Quantity = 1; DisplayOrder = 1 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.Coke.id; Quantity = 1; DisplayOrder = 2 }
    ) | Out-Null
    Set-ComposedBundleChildren -Fixture $fixture -CatalogUrl $CatalogUrl -Bundle $fixture.Items.FamilyBox -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.BurgerMeal.id; Quantity = 2; DisplayOrder = 0 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.Brownie.id; Quantity = 1; DisplayOrder = 1 }
    ) | Out-Null
    Set-ComposedBundleChildren -Fixture $fixture -CatalogUrl $CatalogUrl -Bundle $fixture.Items.GrandFeast -Children @(
        [pscustomobject]@{ MenuItemId = $fixture.Items.FamilyBox.id; Quantity = 1; DisplayOrder = 0 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.SideSalad.id; Quantity = 1; DisplayOrder = 1 },
        [pscustomobject]@{ MenuItemId = $fixture.Items.ChickenWings.id; Quantity = 1; DisplayOrder = 2 }
    ) | Out-Null

    Wait-ForComposedMenuTree -Fixture $fixture -EffectiveMenuUrl $EffectiveMenuUrl -TimeoutSeconds $TimeoutSeconds | Out-Null
    return $fixture
}

Export-ModuleMember -Function @(
    'Get-ComposedCustomerMenu', 'Find-ComposedTopLevelItem', 'Find-ComposedDirectChild',
    'Test-ComposedDirectChildren', 'Wait-ForComposedMenuTree', 'New-ActiveComposedSharedItem',
    'Set-ComposedBundleChildren', 'Update-ComposedMenuItem', 'Get-ComposedBundleComposition',
    'New-ComposedMenuFixture'
)
