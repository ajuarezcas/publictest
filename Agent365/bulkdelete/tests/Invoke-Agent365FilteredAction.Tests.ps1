#requires -Version 7.2

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptPath = Join-Path (Split-Path $PSScriptRoot -Parent) "Invoke-Agent365FilteredAction.ps1"
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) "Agent365-Tests-$([guid]::NewGuid())"
$null = New-Item -ItemType Directory -Path $testRoot
$expectedTenant = "11111111-1111-1111-1111-111111111111"
$foundrySubscription = "77777777-7777-7777-7777-777777777777"
$foundryAccountScope = "/subscriptions/$foundrySubscription/resourceGroups/test/providers/Microsoft.CognitiveServices/accounts/foundry"
$foundryProjectScope = "$foundryAccountScope/projects/project"
$azureUserId = "88888888-8888-8888-8888-888888888888"
$state = @{}
$failures = [System.Collections.Generic.List[string]]::new()

function Assert-Test {
    param([bool]$Condition, [string]$Message)

    if (-not $Condition) {
        throw $Message
    }
}

function Get-Module {
    param([switch]$ListAvailable, [string]$Name)

    if ($state.Mode -ne "MissingModule") {
        [pscustomobject]@{ Name = $Name }
    }
}

function Import-Module {
    param([string]$Name, [string]$ErrorAction)

    if ($state.Mode -eq "ImportFailure") {
        throw "Simulated import failure"
    }
}

function Get-Command {
    param([string]$Name, [string]$Module, [string]$ErrorAction)

    if ($Name -eq "az") {
        $state.AzureLookups++
        if ($state.Mode -ne "MissingAzureCli") {
            [pscustomobject]@{ Name = "az"; Source = "Invoke-TestAzureCli" }
        }
        return
    }

    if ($state.Mode -ne "MissingCommand") {
        $parameters = @{ OutputType = $null; SkipHttpErrorCheck = $null; Headers = $null }

        if ($state.Mode -eq "OldSdk") {
            $parameters.Remove("SkipHttpErrorCheck")
        }

        [pscustomobject]@{
            Name = $Name
            Parameters = $parameters
        }
    }
}

function Invoke-TestAzureCli {
    $cliArguments = @($args)
    $state.AzureCalls++
    $global:LASTEXITCODE = 0
    Assert-Test ($cliArguments -notcontains "--subscription" -and $cliArguments -notcontains "-s") "Azure selected a subscription in the session."
    if ($cliArguments[0] -eq "login") {
        $state.AzureLogins++
        $tenantIndex = [array]::IndexOf($cliArguments, "--tenant")
        Assert-Test ($tenantIndex -ge 0 -and $cliArguments[$tenantIndex + 1] -eq $expectedTenant) "Azure login did not target the Graph tenant."
        Assert-Test ($cliArguments -contains "--skip-subscription-discovery") "Azure login enumerated subscriptions or offered a subscription picker."
        if ($state.Mode -eq "AzureLoginCancelled") {
            $global:LASTEXITCODE = 1
            "Simulated cancelled Azure authentication"
            return
        }
        "[]"
        return
    }
    if ($state.Mode -in @("AzureNoSession", "AzureLoginCancelled") -and $state.AzureLogins -eq 0) {
        $global:LASTEXITCODE = 1
        "ERROR: Please run 'az login' to setup account."
        return
    }
    if ($state.Mode -in @("AzureTokenExpired", "AzureRenewalWrongAccount") -and
        $state.AzureLogins -eq 0 -and ($cliArguments[0..2] -join " ") -eq "ad signed-in-user show") {
        $global:LASTEXITCODE = 1
        "ERROR: AADSTS70043: The refresh token has expired."
        return
    }
    if ($state.Mode -eq "AzureCliFailure") {
        $global:LASTEXITCODE = 1
        "Simulated expired Azure CLI session"
        return
    }
    if ($state.Mode -eq "AzureMalformedJson") {
        "invalid-json"
        return
    }

    if (($cliArguments[0..1] -join " ") -eq "account show") {
        @{
            id = $state.AzureProfileId
            tenantId = $(if ($state.Mode -eq "AzureWrongTenant" -or ($state.Mode -eq "AzureDifferentTenant" -and $state.AzureLogins -eq 0)) { "22222222-2222-2222-2222-222222222222" } else { $expectedTenant })
            environmentName = "AzureCloud"
            user = @{
                name = $(if ($state.Mode -eq "AzureWrongAccount" -or
                    ($state.Mode -eq "AzureDifferentAccount" -and $state.AzureLogins -eq 0) -or
                    ($state.Mode -eq "AzureRenewalWrongAccount" -and $state.AzureLogins -gt 0)) { "another-user" } else { "test" })
                type = "user"
            }
        } | ConvertTo-Json
        return
    }
    if (($cliArguments[0..2] -join " ") -eq "ad signed-in-user show") {
        @{ id = $azureUserId } | ConvertTo-Json
        return
    }

    if ($cliArguments[0] -eq "role" -or $cliArguments[0] -eq "rest") {
        $global:LASTEXITCODE = 1
        "ERROR: Subscription '$foundrySubscription' not found. Check the spelling and casing and try again."
        return
    }
    Assert-Test (($cliArguments[0..1] -join " ") -eq "account get-access-token") "Unexpected Azure CLI operation."
    $tenantIndex = [array]::IndexOf($cliArguments, "--tenant")
    $resourceIndex = [array]::IndexOf($cliArguments, "--resource")
    Assert-Test ($tenantIndex -ge 0 -and $cliArguments[$tenantIndex + 1] -eq $expectedTenant) "ARM token was not requested by tenant."
    Assert-Test ($resourceIndex -ge 0 -and $cliArguments[$resourceIndex + 1] -eq "https://management.azure.com/") "Graph audience was used for the ARM token."
    @{
        accessToken = "test-arm-token"
        tokenType = "Bearer"
        tenant = $(if ($state.Mode -eq "ArmWrongTokenTenant") { "22222222-2222-2222-2222-222222222222" } else { $expectedTenant })
    } | ConvertTo-Json
}

function Invoke-RestMethod {
    param([string]$Method, [uri]$Uri, [hashtable]$Headers, [int]$TimeoutSec, [int]$MaximumRedirection, [string]$ErrorAction)

    $state.ArmCalls++
    Assert-Test ($Method -eq "GET" -and $Uri.Scheme -eq "https" -and $Uri.Host -eq "management.azure.com") "Unexpected ARM transport."
    Assert-Test ($Uri.AbsolutePath -eq "$($state.ExpectedFoundryScope)/providers/Microsoft.Authorization/roleAssignments") "ARM role query did not target the CSV scope."
    Assert-Test ($Headers.Authorization -eq "Bearer test-arm-token" -and $TimeoutSec -eq 60 -and $MaximumRedirection -eq 0) "ARM request used the wrong token or unsafe transport settings."
    $query = [System.Web.HttpUtility]::ParseQueryString($Uri.Query)
    Assert-Test ($query['$filter'] -eq "atScope() and assignedTo('$azureUserId')") "ARM query did not include inherited and transitive group roles for the signed-in user."
    Assert-Test ($query["api-version"] -eq "2022-04-01") "ARM role query omitted condition-aware API version."
    $state.AzureRoleQueries++
    if ($state.Mode -in @("ArmForbidden", "ArmSubscriptionNotFound")) {
        $failure = [System.InvalidOperationException]::new($(if ($state.Mode -eq "ArmForbidden") {
            "AuthorizationFailed: Microsoft.Authorization/roleAssignments/read is required."
        } else {
            "Subscription '$foundrySubscription' not found in ARM."
        }))
        $failure.Data["HttpStatus"] = $(if ($state.Mode -eq "ArmForbidden") { 403 } else { 404 })
        throw $failure
    }
    if ($state.Mode -eq "ArmMalformedPage") {
        return [pscustomobject]@{ unexpected = @() }
    }
    if ($state.Mode -eq "MissingFoundryOwner" -or
        ($state.Mode -eq "FoundryOwnerRevoked" -and $state.AzureRoleQueries -gt 1)) {
        return [pscustomobject]@{ value = @() }
    }
    $properties = [pscustomobject]@{
        roleDefinitionId = "/subscriptions/$foundrySubscription/providers/Microsoft.Authorization/roleDefinitions/$(if ($state.Mode -eq 'WrongFoundryRole') { '99999999-9999-9999-9999-999999999999' } else { 'c883944f-8b7b-4483-af10-35834be79c4a' })"
        roleDefinitionName = "Azure AI Owner"
        scope = $state.AzureAssignmentScope
        principalId = $(if ($state.Mode -eq "GroupFoundryOwner") { "99999999-9999-9999-9999-999999999999" } else { $azureUserId })
        condition = $(if ($state.Mode -eq "ConditionalFoundryOwner") { "Unverified condition" } else { "" })
    }
    $page = [pscustomobject]@{ value = @([pscustomobject]@{ properties = $properties }); nextLink = "" }
    if ($state.Mode -in @("ArmPaged", "ArmUnsafeNextLink", "ArmRepeatedNextLink", "ArmChangedFilter") -and -not $query['$skipToken']) {
        $page.value = @()
        $page.nextLink = $Uri.AbsoluteUri + '&$skipToken=next'
        if ($state.Mode -eq "ArmUnsafeNextLink") { $page.nextLink = $page.nextLink.Replace("management.azure.com", "example.com") }
        if ($state.Mode -eq "ArmRepeatedNextLink") { $page.nextLink = $Uri.AbsoluteUri }
        if ($state.Mode -eq "ArmChangedFilter") { $page.nextLink = $page.nextLink.Replace($azureUserId, "99999999-9999-9999-9999-999999999999") }
    }
    return $page
}

function Get-MgContext {
    if ($state.Mode -eq "NoContext" -or ($state.Mode -eq "AutoConnect" -and $state.Connects -eq 0)) {
        return $null
    }

    [pscustomobject]@{
        Account = "test"
        TenantId = $(if ($state.Mode -eq "WrongTenant" -or ($state.Mode -eq "TenantChanges" -and $state.Reads -ge $state.Count)) { "22222222-2222-2222-2222-222222222222" } else { $expectedTenant })
        Environment = $(if ($state.Mode -eq "WrongEnvironment") { "USGov" } else { "Global" })
        Scopes = $(if ($state.Mode -eq "MissingScope") { @("User.Read") } else { @($state.Scope) })
        AuthType = $(if ($state.Mode -eq "AppOnly") { "AppOnly" } else { "Delegated" })
    }
}

function Connect-MgGraph {
    param([string]$TenantId, [string]$Environment, [string[]]$Scopes, [string]$ContextScope, [switch]$NoWelcome)

    Assert-Test ($TenantId -eq $expectedTenant -and $Environment -eq "Global") "Authentication targeted the wrong tenant or cloud."
    Assert-Test ($ContextScope -eq "CurrentUser") "Automatic authentication did not use the persistent user context."
    $state.Connects++
    $state.RequestedScope = $Scopes[0]
}

function Get-MgRequestContext {
    [pscustomobject]@{
        MaxRetry = $state.MaxRetry
        ClientTimeout = [timespan]::FromSeconds($state.Timeout)
    }
}

function Set-MgRequestContext {
    [CmdletBinding(SupportsShouldProcess)]
    param([int]$MaxRetry, [int]$ClientTimeout)

    $state.MaxRetry = $MaxRetry
    $state.Timeout = $ClientTimeout
    $state.ContextChanges++
}

function Start-Sleep {
    param([int]$Seconds)

    $state.Delays.Add($Seconds)
    $state.ElapsedSeconds += $Seconds
}

function Get-Date {
    param([string]$Format)

    $now = [datetime]::new(2026, 1, 1).AddSeconds($state.ElapsedSeconds)
    if ($Format) {
        return $now.ToString($Format)
    }
    return $now
}

function Write-Progress {
    param([int]$Id, [string]$Activity, [string]$Status, [double]$PercentComplete, [int]$SecondsRemaining, [switch]$Completed)

    Assert-Test ($state.Writes.Count -eq $state.ExpectedWrites) "Deletion progress began before all writes finished."
    $state.Progress.Add(@{ Status = $Status; Completed = $Completed.IsPresent })
}

function Read-Host {
    param([string]$Prompt)

    $state.Prompts++
    Assert-Test ($Prompt.Contains("eliminar $($state.Count - $state.SkippedIds.Count) agentes")) "Delete confirmation does not show the eligible agent count."
    Assert-Test ($Prompt.Contains($expectedTenant)) "Delete confirmation does not show the expected tenant."

    if ($state.Mode -eq "DeclineDelete") {
        return "CANCEL"
    }

    if ($state.Mode -eq "LowercaseDelete") {
        return "delete"
    }

    return "DELETE"
}

function Export-Csv {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(ValueFromPipeline)]
        [object]$InputObject,
        [string]$LiteralPath,
        [string]$Encoding,
        [switch]$Append
    )

    process {
        if (
            ($state.Mode -eq "AuditFailure" -and $InputObject.Result -eq "INTENT") -or
            ($state.Mode -eq "AuditAfterWrite" -and $InputObject.Result -eq "ACCEPTED") -or
            ($state.Mode -eq "DeleteQueryAuditFailure" -and $InputObject.Result -eq "OBSERVED_ABSENT")
        ) {
            throw "Simulated audit failure"
        }

        $InputObject | Microsoft.PowerShell.Utility\Export-Csv `
            -LiteralPath $LiteralPath `
            -Encoding $Encoding -Append:$Append -WhatIf:$false -Confirm:$false
    }
}

function New-TestResponse {
    param([int]$Status, [object]$Body, [int]$RetryAfter = 0)

    $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]$Status)
    $response.Headers.Add("request-id", [guid]::NewGuid().ToString())

    if ($RetryAfter -gt 0) {
        $response.Headers.Add("Retry-After", $RetryAfter.ToString())
    }

    if ($null -ne $Body) {
        $response.Content = [System.Net.Http.StringContent]::new(($Body | ConvertTo-Json -Depth 5))
    }

    return $response
}

function Invoke-MgGraphRequest {
    param(
        [string]$Method,
        [string]$Uri,
        [hashtable]$Headers,
        [string]$OutputType,
        [switch]$SkipHttpErrorCheck,
        [string]$ErrorAction
    )

    Assert-Test ($state.MaxRetry -eq 0 -and $state.Timeout -eq 60) "SDK retries were not disabled per request."
    $expectedChangesBeforeRequest = if ($state.OriginalRetry -eq 0 -and $state.OriginalTimeout -eq 60) { 0 } else { 1 }
    Assert-Test ($state.ContextChanges -eq $expectedChangesBeforeRequest) "Request options reset the SDK client between requests."
    Assert-Test ($OutputType -eq "HttpResponseMessage" -and $SkipHttpErrorCheck) "HTTP diagnostics were not requested."
    Assert-Test ($Headers.ContainsKey("client-request-id")) "Missing client request ID."
    Assert-Test (-not ([uri]$Uri).IsAbsoluteUri -and $Uri -match '^/(v1\.0|beta)/copilot/') "The SDK must receive a Graph-relative URI."
    Assert-Test ($Uri -match '/packages/(T_test-\d+)(?:/(block|unblock))?$') "Unexpected Graph URI: $Uri"
    $packageId = $Matches[1]
    Assert-Test ($packageId -notin $state.SkippedIds) "An excluded agent reached Graph."

    if ($Method -ne "GET") {
        $state.Writes.Add($Method)
        if ($Method -eq "DELETE") {
            $null = $state.DeleteRequestedIds.Add($packageId)
        }
        $reportFile = @(Get-ChildItem -LiteralPath $state.ReportFolder -Filter "*.csv")
        $events = @(Microsoft.PowerShell.Utility\Import-Csv -LiteralPath $reportFile[0].FullName)
        Assert-Test (@($events | Where-Object Result -eq "PRECHECK_OK").Count -eq ($state.Count - $state.SkippedIds.Count)) "A write occurred before full preflight."
        Assert-Test (@($events | Where-Object { $_.PackageId -eq $packageId })[-1].Result -eq "INTENT") "Intent was not persisted before writing."

        if ($state.Mode -eq "WriteAuthCancelled") {
            throw [System.InvalidOperationException]::new("InteractiveBrowserCredential authentication failed: User canceled authentication.")
        }

        if ($state.Mode -eq "WriteDenied" -or ($state.Mode -eq "SecondDeleteDenied" -and $packageId -eq "T_test-2")) {
            return New-TestResponse -Status 403
        }

        if ($state.Mode -eq "WriteThrottled") {
            return New-TestResponse -Status 429 -RetryAfter 4
        }

        if ($state.Mode -eq "ServerWriteFailure") {
            return New-TestResponse -Status 503
        }

        if ($state.Mode -notin @("Pending", "TimeoutBeforeApply", "SlowDelete")) {
            if ($Method -eq "DELETE") {
                $state.Deleted[$packageId] = $true
            }
            else {
                $state.Blocked[$packageId] = $Uri.EndsWith("/block")
            }
        }

        if ($state.Mode -in @("TimeoutAfterApply", "TimeoutBeforeApply")) {
            throw [System.Net.Http.HttpRequestException]::new("Simulated timeout with unknown server outcome")
        }

        return New-TestResponse -Status 204
    }

    Assert-Test ($state.VerifyOnly -or $state.Action -ne "Delete" -or -not $state.DeleteRequestedIds.Contains($packageId)) "A GET was sent after DELETE."
    $state.Reads++
    $state.PerPackageReads[$packageId]++
    $ordinal = $state.PerPackageReads[$packageId]

    if (
        $state.Mode -eq "AuthCancelled" -or
        ($state.Mode -eq "VerifyAuthCancelled" -and $ordinal -ge 3)
    ) {
        throw [System.InvalidOperationException]::new("InteractiveBrowserCredential authentication failed: User canceled authentication.")
    }
    if ($state.Mode -eq "NestedAuthFailure") {
        throw [System.InvalidOperationException]::new(
            "Graph request failed.",
            [System.InvalidOperationException]::new("DeviceCodeCredential authentication failed: Authentication required.")
        )
    }
    if ($state.Mode -eq "AuthUnauthorized") {
        return New-TestResponse -Status 401
    }

    $isDeletionVerification = $state.Action -eq "Delete" -and ($state.VerifyOnly -or $ordinal -ge 3)
    if ($isDeletionVerification) {
        Assert-Test ($state.Writes.Count -eq $state.ExpectedWrites) "Deletion verification began before all writes finished."
        if ($state.Mode -eq "SlowDelete") {
            $state.ElapsedSeconds += 200
        }
        $version = if ($Uri.StartsWith("/beta/")) { "beta" } else { "v1.0" }
        $versionKey = "$packageId|$version"
        if (-not $state.VersionReads.ContainsKey($versionKey)) {
            $state.VersionReads[$versionKey] = 0
        }
        $state.VersionReads[$versionKey]++
        $versionOrdinal = $state.VersionReads[$versionKey]
    }

    if ($state.Mode -eq "InvalidSdkUri") {
        throw [System.UriFormatException]::new("Simulated invalid SDK authentication endpoint")
    }

    if ($state.Mode -eq "ReadThrottle" -and $state.Reads -eq 1) {
        return New-TestResponse -Status 429 -RetryAfter 4
    }

    if ($state.Mode -eq "LongRetryAfter") {
        return New-TestResponse -Status 429 -RetryAfter 120
    }

    if ($state.Mode -eq "ReadUnavailable") {
        return New-TestResponse -Status 503
    }

    if ($state.Mode -eq "ReadForbidden" -or ($state.Mode -eq "VerifyForbidden" -and $state.Writes.Count -gt 0)) {
        return New-TestResponse -Status 403
    }

    if ($isDeletionVerification -and $state.Mode -eq "BetaVerifyForbidden" -and $version -eq "beta") {
        return New-TestResponse -Status 403
    }

    $forcePresent = $isDeletionVerification -and (
        ($state.Mode -eq "ApiMismatch" -and $version -eq "v1.0") -or
        ($state.Mode -eq "ReappearsAfter404" -and $versionOrdinal -eq 2) -or
        $state.Mode -eq "PlatformChangesAfterWrite"
    )
    if ($state.Deleted[$packageId] -and -not $forcePresent) {
        if (
            $ordinal -ge 9 -or
            ($state.Mode -notin @("DelayedDelete", "StaggeredDelete")) -or
            ($state.Mode -eq "StaggeredDelete" -and $packageId -eq "T_test-1")
        ) {
            return New-TestResponse -Status 404
        }
    }

    $number = $packageId.Substring("T_test-".Length)
    $agent = @{
        id = $packageId
        displayName = "$($state.NamePrefix)$number"
        type = $state.GraphType
        platform = $state.Platforms[$packageId]
        publisher = "Test"
        isBlocked = $state.Blocked[$packageId]
        version = "1.0"
        lastModifiedDateTime = "2026-01-01T00:00:00Z"
    }

    switch ($state.Mode) {
        "MissingName" { $agent.Remove("displayName") }
        "MissingBlocked" { $agent.Remove("isBlocked") }
        "WrongId" { $agent.id = "T_other" }
        "LobType" { $agent.type = "lob" }
        "MissingType" { $agent.Remove("type") }
        "EmptyType" { $agent.type = " " }
        "WrongType" { $agent.type = "external" }
        "WrongPlatform" { $agent.platform = "teams" }
        "MissingPlatform" { $agent.Remove("platform") }
        "PlatformChangesOnRecheck" { if ($ordinal -ge 2) { $agent.platform = "teams" } }
        "PlatformChangesAfterWrite" { if ($state.Writes.Count -gt 0) { $agent.platform = "teams" } }
        "WrongPublisher" { $agent.publisher = "Other" }
        "EntraMatch" { $agent.agentIdentityId = "33333333-3333-3333-3333-333333333333" }
        "EntraNull" { $agent.agentIdentityId = $null }
        "EntraMismatch" { $agent.agentIdentityId = "44444444-4444-4444-4444-444444444444" }
        "LateBadName" { if ($number -eq "2") { $agent.displayName = "Unexpected" } }
        "Drift" { if ($ordinal -ge 2) { $agent.version = "2.0" } }
        "UnblockedBeforeDelete" { if ($ordinal -ge 2) { $agent.isBlocked = $false } }
    }

    return New-TestResponse -Status 200 -Body $agent
}

$cases = @(
    @{ Name = "Foundry group Owner uses immutable role ID"; Mode = "GroupFoundryOwner"; Platform = "Microsoft Foundry"; Action = "Validate"; Result = "VALID"; RbacEvents = 1; MatrixWrite = "Intentable"; MatrixFoundryRead = "Lectura + RBAC"; MatrixFoundryDelete = "Intentable"; AzureCalls = 3 },
    @{ Name = "Foundry project Owner"; Platform = "Foundry"; AzureAssignmentScope = $foundryProjectScope; Action = "Validate"; Result = "VALID"; RbacEvents = 1 },
    @{ Name = "Foundry account resource scope"; Platform = "Foundry"; FoundryResourceId = $foundryAccountScope; TargetScope = $foundryAccountScope; Action = "Validate"; Result = "VALID"; RbacEvents = 1 },
    @{ Name = "Foundry missing resource ID"; Platform = "Foundry"; FoundryResourceId = ""; Action = "Validate"; Error = "Foundry resource Id"; NoAuth = $true },
    @{ Name = "Foundry malformed resource ID"; Platform = "Foundry"; FoundryResourceId = "/subscriptions/invalid/accounts/test"; Action = "Delete"; Error = "ARM ID valido"; NoAuth = $true },
    @{ Name = "Foundry missing Azure CLI"; Mode = "MissingAzureCli"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; Output = @("Falta Azure CLI") },
    @{ Name = "Foundry Azure CLI authentication failure"; Mode = "AzureCliFailure"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; Output = @("Simulated expired Azure CLI session") },
    @{ Name = "Azure active subscription need not match CSV scope"; AzureProfileId = "99999999-9999-9999-9999-999999999999"; Platform = "Foundry"; Action = "Validate"; Result = "VALID"; RbacEvents = 1; AzureCalls = 3; AzureLogins = 0 },
    @{ Name = "ARM paginated Owner is detected"; Mode = "ArmPaged"; Platform = "Foundry"; Action = "Validate"; Result = "VALID"; RbacEvents = 1; AzureCalls = 3; AzureLogins = 0; ArmCalls = 2 },
    @{ Name = "ARM forbidden is not repaired by login"; Mode = "ArmForbidden"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; AzureLogins = 0; ArmCalls = 1; Output = @("HTTP 403", "Microsoft.Authorization/roleAssignments/read") },
    @{ Name = "ARM missing subscription does not select or authenticate"; Mode = "ArmSubscriptionNotFound"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; AzureLogins = 0; ArmCalls = 1; Output = @("HTTP 404") },
    @{ Name = "ARM malformed response fails explicitly"; Mode = "ArmMalformedPage"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; ArmCalls = 1; Output = @("falta el array value") },
    @{ Name = "ARM paging cannot send token to another host"; Mode = "ArmUnsafeNextLink"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; ArmCalls = 1; Output = @("fuera del endpoint y ambito permitidos") },
    @{ Name = "ARM paging cannot change checked user"; Mode = "ArmChangedFilter"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; ArmCalls = 1; Output = @("version, usuario o tenant diferentes") },
    @{ Name = "ARM repeated paging does not loop"; Mode = "ArmRepeatedNextLink"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; ArmCalls = 1; Output = @("paginacion RBAC repetida") },
    @{ Name = "ARM token tenant must match Graph"; Mode = "ArmWrongTokenTenant"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; ArmCalls = 0; Output = @("token ARM Bearer valido para el tenant esperado") },
    @{ Name = "Azure tenant-only authentication is reused"; AzureProfileId = $expectedTenant; Platform = "Foundry"; Count = 2; Action = "Validate"; Result = "VALID"; RbacEvents = 2; AzureCalls = 6; AzureLogins = 0 },
    @{ Name = "Azure signs in once without subscription discovery"; Mode = "AzureNoSession"; Platform = "Foundry"; Count = 2; Action = "Validate"; Result = "VALID"; RbacEvents = 2; AzureCalls = 9; AzureLogins = 1 },
    @{ Name = "Azure aligns tenant with Graph once"; Mode = "AzureDifferentTenant"; Platform = "Foundry"; Action = "Validate"; Result = "VALID"; RbacEvents = 1; AzureCalls = 6; AzureLogins = 1 },
    @{ Name = "Azure aligns account with Graph once"; Mode = "AzureDifferentAccount"; Platform = "Foundry"; Action = "Validate"; Result = "VALID"; RbacEvents = 1; AzureCalls = 6; AzureLogins = 1 },
    @{ Name = "Azure expired token is renewed once and reused"; Mode = "AzureTokenExpired"; Platform = "Foundry"; Count = 2; Action = "Validate"; Result = "VALID"; RbacEvents = 2; AzureCalls = 9; AzureLogins = 1 },
    @{ Name = "Azure renewal cannot change Graph execution identity"; Mode = "AzureRenewalWrongAccount"; Platform = "Foundry"; Count = 2; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; AzureCalls = 4; AzureLogins = 1; Output = @("no coincide con la cuenta Graph", "No se repetira el inicio de sesion") },
    @{ Name = "Azure cancelled login is not repeated per agent"; Mode = "AzureLoginCancelled"; Platform = "Foundry"; Count = 2; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; AzureCalls = 2; AzureLogins = 1; Output = @("Simulated cancelled Azure authentication", "No se repetira el inicio de sesion") },
    @{ Name = "Foundry invalid Azure CLI response"; Mode = "AzureMalformedJson"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; Output = @("respuesta JSON invalida") },
    @{ Name = "Foundry different Azure tenant after login rejected"; Mode = "AzureWrongTenant"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; AzureLogins = 1; Output = @("y el tenant") },
    @{ Name = "Foundry different Azure account"; Mode = "AzureWrongAccount"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; Output = @("no coincide con la cuenta Graph") },
    @{ Name = "Foundry Owner missing"; Mode = "MissingFoundryOwner"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; RbacEvents = 0; MatrixWrite = "Intentable"; MatrixFoundryRead = "RBAC pendiente"; MatrixFoundryDelete = "RBAC pendiente"; AzureCalls = 3 },
    @{ Name = "Foundry role name alone is insufficient"; Mode = "WrongFoundryRole"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; RbacEvents = 0 },
    @{ Name = "Foundry agent-only role is insufficient"; Platform = "Foundry"; AzureAssignmentScope = "$foundryProjectScope/agents/test"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; RbacEvents = 0 },
    @{ Name = "Foundry unrelated resource role is insufficient"; Platform = "Foundry"; AzureAssignmentScope = "$foundryAccountScope-other"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; RbacEvents = 0 },
    @{ Name = "Foundry conditional assignment is not certified"; Mode = "ConditionalFoundryOwner"; Platform = "Foundry"; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 0; RbacEvents = 0 },
    @{ Name = "Foundry RBAC failure cancels mixed Delete batch"; Mode = "MissingFoundryOwner"; Platforms = @("Foundry", "Copilot Studio"); Count = 2; Action = "Delete"; Error = "prevalidacion"; Result = "NOT_PROCESSED"; Results = @{ "T_test-1" = "ERROR" }; Reads = 1; RbacEvents = 0 },
    @{ Name = "Foundry Owner revoked before Delete"; Mode = "FoundryOwnerRevoked"; Platform = "Foundry"; Action = "Delete"; Error = "estados sin confirmar"; Result = "ERROR"; Reads = 2; RbacEvents = 1 },
    @{ Name = "single validation"; Action = "Validate"; Result = "VALID"; Scope = "CopilotPackages.Read.All"; PlatformWarning = $false; MatrixWrite = "Sin RW"; MatrixFoundryRead = "RBAC pendiente"; MatrixFoundryDelete = "Sin RW"; AzureCalls = 0; Output = @("Sesion de Graph existente validada: se reutiliza sin forzar autenticacion interactiva.") },
    @{ Name = "application read validation does not enable writes"; Mode = "AppOnly"; Action = "Validate"; Result = "VALID"; MatrixWrite = "Delegated req"; MatrixFoundryRead = "RBAC pendiente"; MatrixFoundryDelete = "Delegated req"; AzureCalls = 0 },
    @{ Name = "partial Foundry RBAC does not enable platform Delete"; Mode = "FoundryOwnerRevoked"; Platform = "Foundry"; Count = 2; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Results = @{ "T_test-1" = "VALID" }; Reads = 1; RbacEvents = 1; MatrixWrite = "Intentable"; MatrixFoundryRead = "RBAC pendiente"; MatrixFoundryDelete = "RBAC pendiente"; AzureCalls = 6; Output = @("Foundry Owner (Azure): 1/2 agentes verificados") },
    @{ Name = "compact output wraps long agent names"; NamePrefix = "Agent-with-a-long-unbroken-name-that-must-not-be-truncated-"; Action = "Block"; Result = "CONFIRMED"; Writes = 1 },
    @{ Name = "multiple validation"; Action = "Validate"; Count = 3; Result = "VALID"; Output = @("leidos 3 agentes del CSV", "validados en Graph: 3 agentes", "Resultado VALID: 3 agentes.") },
    @{ Name = "already configured SDK client is reused"; Action = "Block"; Count = 2; Result = "CONFIRMED"; Writes = 2; InitialRetry = 0; InitialTimeout = 60 },
    @{ Name = "automatic login"; Mode = "AutoConnect"; Action = "Validate"; Result = "VALID"; Scope = "CopilotPackages.Read.All"; Output = @("No hay sesion de Graph. Se solicitara autenticacion automaticamente para Validate", "El SDK puede reutilizar credenciales guardadas") },
    @{ Name = "missing module"; Mode = "MissingModule"; Error = "Falta el modulo" },
    @{ Name = "import failure"; Mode = "ImportFailure"; Error = "No se pudo importar" },
    @{ Name = "missing command"; Mode = "MissingCommand"; Error = "no proporciona" },
    @{ Name = "old SDK"; Mode = "OldSdk"; Error = "Actualice" },
    @{ Name = "SDK URI diagnostics"; Mode = "InvalidSdkUri"; Error = "Restablezca la sesion"; Reads = 1 },
    @{ Name = "cancelled authentication stops repeated SDK calls"; Mode = "AuthCancelled"; Count = 3; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 1; Output = @("Se suspenden las solicitudes a Graph", "Solicitud omitida: la autenticacion de Graph ya fallo") },
    @{ Name = "nested authentication failure stops SDK calls"; Mode = "NestedAuthFailure"; Count = 2; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 1 },
    @{ Name = "401 stops SDK calls for the run"; Mode = "AuthUnauthorized"; Count = 2; Action = "Validate"; Error = "prevalidacion"; Result = "ERROR"; Reads = 1 },
    @{ Name = "write authentication failure is not retried or reconciled"; Mode = "WriteAuthCancelled"; Count = 2; Action = "Block"; Error = "estados sin confirmar"; Result = "ERROR"; Reads = 3; Writes = 1 },
    @{ Name = "block verification authentication failure"; Mode = "VerifyAuthCancelled"; Action = "Block"; Error = "estados sin confirmar"; Result = "UNCONFIRMED"; Reads = 3; Writes = 1 },
    @{ Name = "delete does not trigger post-write authentication"; Mode = "VerifyAuthCancelled"; Count = 2; Action = "Delete"; Result = "ACCEPTED"; Reads = 4; Writes = 2 },
    @{ Name = "report verification authentication fails once"; Mode = "AuthCancelled"; Count = 2; Action = "Delete"; VerifyOnly = $true; Error = "estados sin confirmar"; Result = "UNCONFIRMED"; Reads = 1; Progress = $true },
    @{ Name = "no authentication"; Mode = "NoContext"; Error = "No se pudo establecer" },
    @{ Name = "wrong tenant"; Mode = "WrongTenant"; Error = "Tenant incorrecto" },
    @{ Name = "wrong cloud"; Mode = "WrongEnvironment"; Error = "entorno" },
    @{ Name = "missing scope"; Mode = "MissingScope"; Error = "no contiene el permiso" },
    @{ Name = "read scope cannot write"; Scope = "CopilotPackages.Read.All"; Error = "no contiene el permiso" },
    @{ Name = "app-only cannot write"; Mode = "AppOnly"; Error = "Delegated" },
    @{ Name = "empty CSV"; Count = 0; Error = "no contiene registros"; NoAuth = $true },
    @{ Name = "empty ID"; EmptyId = $true; Error = "no tienen Title ID"; NoAuth = $true },
    @{ Name = "complete preflight"; Mode = "LateBadName"; Count = 2; Error = "prevalidacion"; Reads = 2; Output = @("validados en Graph: 1 agentes", "Resultado ERROR: 1 agentes.", "Resultado NOT_PROCESSED: 1 agentes.") },
    @{ Name = "missing Graph name"; Mode = "MissingName"; SkipName = $true; Error = "prevalidacion" },
    @{ Name = "missing boolean state"; Mode = "MissingBlocked"; Error = "prevalidacion" },
    @{ Name = "different Graph ID"; Mode = "WrongId"; Error = "prevalidacion" },
    @{ Name = "LOB type validation"; Mode = "LobType"; Action = "Validate"; Result = "VALID" },
    @{ Name = "LOB type confirmed block"; Mode = "LobType"; Result = "CONFIRMED"; Writes = 1 },
    @{ Name = "missing Graph type"; Mode = "MissingType"; Error = "prevalidacion" },
    @{ Name = "empty Graph type"; Mode = "EmptyType"; Error = "prevalidacion" },
    @{ Name = "non-LOB validation"; Mode = "WrongType"; PublisherType = "Store"; Action = "Validate"; Result = "VALID" },
    @{ Name = "non-LOB delete"; Mode = "WrongType"; PublisherType = "Store"; Action = "Delete"; Result = "ACCEPTED"; Writes = 1 },
    @{ Name = "different Graph platform"; Mode = "WrongPlatform"; Error = "prevalidacion" },
    @{ Name = "missing Graph platform"; Mode = "MissingPlatform"; Error = "prevalidacion"; Result = "ERROR" },
    @{ Name = "empty CSV platform"; Platform = ""; Error = "Platform vacia"; NoAuth = $true },
    @{ Name = "SharePoint validation"; Platform = "SharePoint"; Action = "Validate"; Result = "VALID"; PlatformWarning = $true; Output = @("1 de 1 agentes del CSV (SharePoint)") },
    @{ Name = "Agent Builder export alias batch"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Count = 2; Action = "Validate"; Result = "VALID"; PlatformWarning = $false },
    @{ Name = "Agent Builder alias before and after write"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Action = "Block"; Result = "CONFIRMED"; Writes = 1 },
    @{ Name = "shared Agent Builder unblock"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; PublisherType = "Shared"; GraphType = "shared"; Action = "Unblock"; Blocked = $true; Result = "CONFIRMED"; Writes = 1 },
    @{ Name = "shared Agent Builder delete without verification"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; PublisherType = "Shared"; GraphType = "shared"; Mode = "DelayedDelete"; Count = 2; Action = "Delete"; Result = "ACCEPTED"; Writes = 2 },
    @{ Name = "Agent Builder block WhatIf"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Action = "Block"; WhatIf = $true; Result = "WHATIF" },
    @{ Name = "Agent Builder delete WhatIf"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Action = "Delete"; WhatIf = $true; Result = "WHATIF"; Prompts = 0 },
    @{ Name = "Agent Builder block platform drift before write"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Mode = "PlatformChangesOnRecheck"; Action = "Block"; Error = "errores o estados"; Result = "ERROR" },
    @{ Name = "Agent Builder delete platform drift before write"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Mode = "PlatformChangesOnRecheck"; Action = "Delete"; Error = "errores o estados"; Result = "ERROR" },
    @{ Name = "Agent Builder block platform drift after write"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Mode = "PlatformChangesAfterWrite"; Action = "Block"; Error = "estados sin confirmar"; Result = "UNCONFIRMED"; Writes = 1 },
    @{ Name = "Agent Builder delete does not check post-write drift"; Platform = "Agent Builder in Microsoft 365 Copilot"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Mode = "PlatformChangesAfterWrite"; Action = "Delete"; Result = "ACCEPTED"; Writes = 1; Reads = 2 },
    @{ Name = "Agent Builder reverse alias"; Platform = "Microsoft 365 Copilot Agent Builder"; GraphPlatform = "Agent Builder in Microsoft 365 Copilot"; Action = "Validate"; Result = "VALID"; PlatformWarning = $false },
    @{ Name = "unknown Agent Builder label not guessed"; Platform = "Agent Builder"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Action = "Validate"; Error = "plataforma de Graph" },
    @{ Name = "Foundry alias mixed validation"; Platforms = @("Agent Builder in Microsoft 365 Copilot", "Agent Builder in Microsoft 365 Copilot", "Microsoft Foundry"); GraphPlatforms = @("Microsoft 365 Copilot Agent Builder", "Microsoft 365 Copilot Agent Builder", "Foundry"); Count = 3; Action = "Validate"; Result = "VALID"; PlatformWarning = $false },
    @{ Name = "Foundry reverse alias"; Platform = "Foundry"; GraphPlatform = "Microsoft Foundry"; Action = "Validate"; Result = "VALID" },
    @{ Name = "Foundry alias before and after block"; Platform = "Microsoft Foundry"; GraphPlatform = "Foundry"; Action = "Block"; Result = "CONFIRMED"; Writes = 1 },
    @{ Name = "Foundry unblock skipped"; Platform = "Microsoft Foundry"; GraphPlatform = "Foundry"; Action = "Unblock"; Blocked = $true; Result = "SKIPPED_PLATFORM"; SkippedIds = @("T_test-1"); Reads = 0; Prompts = 0; Output = @("Unblock: 0 agentes elegibles; 1 agentes omitidos por plataforma.", "No hay agentes elegibles para Unblock.") },
    @{ Name = "unblock skips Foundry aliases in mixed batch"; Platforms = @("Microsoft Foundry", "Copilot Studio", " fOuNdRy ", "Agent Builder in Microsoft 365 Copilot", "SharePoint"); GraphPlatforms = @("Foundry", "Copilot Studio", "Foundry", "Microsoft 365 Copilot Agent Builder", "SharePoint"); Count = 5; Action = "unblock"; Blocked = $true; Result = "CONFIRMED"; SkippedIds = @("T_test-1", "T_test-3"); Reads = 9; Writes = 3; Stop = $true; Output = @("Unblock: 3 agentes elegibles; 2 agentes omitidos por plataforma.", "Resultado SKIPPED_PLATFORM: 2 agentes.", "Resultado CONFIRMED: 3 agentes.") },
    @{ Name = "unblock Foundry omitted in WhatIf"; Platforms = @("Foundry", "Copilot Studio"); Count = 2; Action = "Unblock"; WhatIf = $true; Blocked = $true; Result = "WHATIF"; SkippedIds = @("T_test-1"); Reads = 1; Prompts = 0; Output = @("Resultado SKIPPED_PLATFORM: 1 agentes.", "Resultado WHATIF: 1 agentes.") },
    @{ Name = "unblock skips audited before eligible preflight fails"; Platforms = @("Copilot Studio", "Foundry"); Count = 2; Action = "Unblock"; Mode = "WrongPlatform"; Stop = $true; Error = "prevalidacion"; Result = "ERROR"; SkippedIds = @("T_test-2"); Reads = 1; Prompts = 0 },
    @{ Name = "unblock all Foundry aliases omitted"; Platforms = @("Microsoft Foundry", "Foundry"); Count = 2; Action = "Unblock"; Result = "SKIPPED_PLATFORM"; SkippedIds = @("T_test-1", "T_test-2"); Reads = 0; Prompts = 0; Output = @("Resultado SKIPPED_PLATFORM: 2 agentes.", "No hay agentes elegibles para Unblock.") },
    @{ Name = "unknown Foundry label not guessed"; Platform = "Azure AI Foundry"; GraphPlatform = "Foundry"; Action = "Validate"; Error = "plataforma de Graph" },
    @{ Name = "Foundry deletion without verification"; Platform = "Microsoft Foundry"; GraphPlatform = "Foundry"; Mode = "DelayedDelete"; Action = "Delete"; Result = "ACCEPTED"; Writes = 1; Reads = 2; Waits = 0; Prompts = 1; PlatformWarning = $false },
    @{ Name = "Foundry deletion reverse alias"; Platform = "Foundry"; GraphPlatform = "Microsoft Foundry"; Action = "Delete"; Result = "ACCEPTED"; Writes = 1; PlatformWarning = $false },
    @{ Name = "Foundry deletion aliases in WhatIf"; Platforms = @("Microsoft Foundry", "fOuNdRy"); GraphPlatforms = @("Foundry", "Foundry"); Count = 2; Action = "Delete"; WhatIf = $true; Result = "WHATIF"; Reads = 2; Prompts = 0; PlatformWarning = $false; Output = @("Delete: 2 agentes elegibles; 0 agentes omitidos por plataforma.", "Resultado WHATIF: 2 agentes.") },
    @{ Name = "delete only eligible agents in mixed batch"; Platforms = @("Foundry", "Copilot Studio", "SharePoint", "Agent Builder in Microsoft 365 Copilot"); GraphPlatforms = @("Foundry", "Copilot Studio", "SharePoint", "Microsoft 365 Copilot Agent Builder"); Count = 4; Action = "Delete"; Result = "ACCEPTED"; Writes = 3; Reads = 6; Prompts = 1; SkippedIds = @("T_test-3"); Stop = $true; Output = @("Delete: 3 agentes elegibles; 1 agentes omitidos por plataforma.", "Resultado SKIPPED_PLATFORM: 1 agentes.", "Resultado ACCEPTED: 3 agentes.") },
    @{ Name = "delete mixed WhatIf excludes other platforms"; Platforms = @("SharePoint", "Copilot Studio"); Count = 2; Action = "Delete"; WhatIf = $true; Result = "WHATIF"; Reads = 1; Prompts = 0; SkippedIds = @("T_test-1"); Output = @("Resultado SKIPPED_PLATFORM: 1 agentes.", "Resultado WHATIF: 1 agentes.") },
    @{ Name = "delete all platforms excluded"; Platforms = @("Other platform", "SharePoint"); Count = 2; Action = "Delete"; Stop = $true; Result = "SKIPPED_PLATFORM"; Reads = 0; Prompts = 0; SkippedIds = @("T_test-1", "T_test-2"); Output = @("No hay agentes elegibles para Delete.", "Resultado SKIPPED_PLATFORM: 2 agentes.") },
    @{ Name = "delete skips preserved on preflight failure"; Platforms = @("Copilot Studio", "SharePoint"); Count = 2; Action = "Delete"; Mode = "WrongPlatform"; Stop = $true; Error = "prevalidacion"; Result = "ERROR"; Reads = 1; Prompts = 0; SkippedIds = @("T_test-2") },
    @{ Name = "mixed platform batch"; Platforms = @("Copilot Studio", "SharePoint"); Count = 2; Action = "Block"; Result = "CONFIRMED"; Writes = 2 },
    @{ Name = "mixed platform deletion"; Platforms = @("Copilot Studio", "Agent Builder in Microsoft 365 Copilot"); GraphPlatforms = @("Copilot Studio", "Microsoft 365 Copilot Agent Builder"); Count = 2; Action = "Delete"; Result = "ACCEPTED"; Writes = 2; PlatformWarning = $false },
    @{ Name = "verify other platform from old report"; Platform = "SharePoint"; Action = "Delete"; Mode = "DelayedDelete"; VerifyOnly = $true; Result = "CONFIRMED"; Progress = $true; PlatformWarning = $false },
    @{ Name = "verify Agent Builder platform from report"; SourcePlatform = "Agent Builder in Microsoft 365 Copilot"; SourcePlatformAlternate = "Microsoft 365 Copilot Agent Builder"; ExpectedReportPlatform = "Microsoft 365 Copilot Agent Builder"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Action = "Delete"; Mode = "DelayedDelete"; VerifyOnly = $true; Result = "CONFIRMED"; Progress = $true },
    @{ Name = "verify Foundry aliases from report"; SourcePlatform = "Microsoft Foundry"; SourcePlatformAlternate = "Foundry"; ExpectedReportPlatform = "Foundry"; GraphPlatform = "Microsoft Foundry"; Action = "Delete"; Mode = "DelayedDelete"; VerifyOnly = $true; Result = "CONFIRMED"; Progress = $true },
    @{ Name = "verify report rejects different platform"; SourcePlatform = "SharePoint"; ExpectedReportPlatform = "SharePoint"; GraphPlatform = "Microsoft 365 Copilot Agent Builder"; Action = "Delete"; Mode = "DelayedDelete"; VerifyOnly = $true; Result = "UNCONFIRMED"; Error = "estados sin confirmar"; Progress = $true },
    @{ Name = "verify report rejects contradictory platforms"; SourcePlatform = "Copilot Studio"; SourcePlatformAlternate = "SharePoint"; Action = "Delete"; VerifyOnly = $true; Error = "plataformas contradictorias"; NoAuth = $true },
    @{ Name = "different Graph publisher"; Mode = "WrongPublisher"; Error = "prevalidacion" },
    @{ Name = "Entra identity matches"; Mode = "EntraMatch"; EntraId = $true; Action = "Validate"; Result = "VALID" },
    @{ Name = "null Entra identity is informative"; Mode = "EntraNull"; EntraId = $true; Action = "Validate"; Result = "VALID_WITH_WARNINGS"; EntraWarning = $true },
    @{ Name = "absent Entra field is informative"; EntraId = $true; Action = "Validate"; Result = "VALID_WITH_WARNINGS"; EntraWarning = $true },
    @{ Name = "null Entra identity permits checked block"; Mode = "EntraNull"; EntraId = $true; Result = "CONFIRMED"; Writes = 1; EntraWarning = $true },
    @{ Name = "different Entra identity blocks batch"; Mode = "EntraMismatch"; EntraId = $true; SkipName = $true; Count = 2; Error = "La identidad Entra de Graph no coincide" },
    @{ Name = "WhatIf report"; WhatIf = $true; Result = "WHATIF" },
    @{ Name = "WhatIf batch counts"; WhatIf = $true; Count = 3; Result = "WHATIF"; Output = @("Modo: Simulacion", "Simulacion: Block del agente 3 de 3", "Resultado WHATIF: 3 agentes.") },
    @{ Name = "standalone default beside script"; Action = "Validate"; Standalone = $true; Result = "VALID" },
    @{ Name = "missing nested report folders"; Nested = $true; WhatIf = $true; Result = "WHATIF" },
    @{ Name = "file blocks report folder"; FolderConflict = $true; Reads = 0; Error = "No se pudo preparar la carpeta de reportes" },
    @{ Name = "confirmed block"; Result = "CONFIRMED"; Writes = 1 },
    @{ Name = "confirmed unblock"; Action = "Unblock"; Blocked = $true; Result = "CONFIRMED"; Writes = 1 },
    @{ Name = "idempotent block"; Blocked = $true; Result = "NO_CHANGE" },
    @{ Name = "snapshot changed"; Mode = "Drift"; Error = "errores o estados" },
    @{ Name = "session changed tenant"; Mode = "TenantChanges"; Error = "errores o estados" },
    @{ Name = "audit before write"; Mode = "AuditFailure"; Error = "persistir el reporte" },
    @{ Name = "audit after write"; Mode = "AuditAfterWrite"; Count = 2; Error = "persistir el reporte"; Writes = 1 },
    @{ Name = "read retry"; Mode = "ReadThrottle"; Action = "Validate"; Result = "VALID"; Reads = 2; Delay = 4 },
    @{ Name = "long Retry-After"; Mode = "LongRetryAfter"; Error = "prevalidacion"; Reads = 1 },
    @{ Name = "bounded read retries"; Mode = "ReadUnavailable"; Error = "prevalidacion"; Reads = 4 },
    @{ Name = "no retry on 403"; Mode = "ReadForbidden"; Error = "prevalidacion"; Reads = 1 },
    @{ Name = "no write retry on 429"; Mode = "WriteThrottled"; Error = "errores o estados"; Writes = 1 },
    @{ Name = "stop records untouched"; Mode = "WriteDenied"; Count = 2; Stop = $true; Untouched = $true; Error = "errores o estados"; Writes = 1; Output = @("Resultado ERROR: 1 agentes.", "Resultado NOT_PROCESSED: 1 agentes.") },
    @{ Name = "no write retry on 503"; Mode = "ServerWriteFailure"; Error = "errores o estados"; Writes = 1; Result = "UNCONFIRMED" },
    @{ Name = "timeout reconciled"; Mode = "TimeoutAfterApply"; Result = "CONFIRMED"; Writes = 1; Uncertain = $true },
    @{ Name = "timeout not applied"; Mode = "TimeoutBeforeApply"; Error = "errores o estados"; Result = "UNCONFIRMED"; Writes = 1; Uncertain = $true },
    @{ Name = "verification denied"; Mode = "VerifyForbidden"; Error = "errores o estados"; Result = "UNCONFIRMED"; Writes = 1 },
    @{ Name = "pending is not success"; Mode = "Pending"; Error = "errores o estados"; Result = "UNCONFIRMED"; Writes = 1 },
    @{ Name = "delete unblocked package"; Action = "Delete"; Result = "ACCEPTED"; Writes = 1 },
    @{ Name = "delete unblocked batch"; Action = "Delete"; Count = 2; Result = "ACCEPTED"; Writes = 2; Reads = 4; Waits = 0; Output = @("Aplicacion de cambios: Delete del agente 2 de 2", "Resultado ACCEPTED: 2 agentes.") },
    @{ Name = "manual delete delayed visibility"; Action = "Delete"; VerifyOnly = $true; Mode = "DelayedDelete"; Result = "CONFIRMED"; Reads = 14; Delay = 1; Waits = 30; Progress = $true },
    @{ Name = "manual delete staggered visibility"; Action = "Delete"; VerifyOnly = $true; Mode = "StaggeredDelete"; Count = 2; Result = "CONFIRMED"; Reads = 20; Waits = 30; Progress = $true },
    @{ Name = "accepted Delete does not wait for propagation"; Action = "Delete"; Mode = "Pending"; Result = "ACCEPTED"; Writes = 1; Reads = 2; Waits = 0; Output = @("ACCEPTED no confirma ausencia", "Resultado ACCEPTED: 1 agentes.") },
    @{ Name = "manual delete 404 streak resets after presence"; Action = "Delete"; VerifyOnly = $true; Mode = "ReappearsAfter404"; Result = "CONFIRMED"; Reads = 10; Waits = 20; Progress = $true },
    @{ Name = "manual delete versions disagree"; Action = "Delete"; VerifyOnly = $true; Mode = "ApiMismatch"; Result = "UNCONFIRMED"; Reads = 120; Waits = 300; Progress = $true; Error = "estados sin confirmar"; Discrepancy = $true },
    @{ Name = "manual delete beta permission is not absence"; Action = "Delete"; VerifyOnly = $true; Mode = "BetaVerifyForbidden"; Result = "UNCONFIRMED"; Reads = 2; Waits = 0; Progress = $true; Error = "estados sin confirmar" },
    @{ Name = "manual delete observation audit failure"; Action = "Delete"; VerifyOnly = $true; Mode = "DeleteQueryAuditFailure"; Reads = 1; Waits = 0; Progress = $true; Error = "persistir el reporte" },
    @{ Name = "manual delete slow requests respect deadline"; Action = "Delete"; VerifyOnly = $true; Mode = "SlowDelete"; Count = 2; Result = "UNCONFIRMED"; Reads = 2; Waits = 0; Progress = $true; Error = "estados sin confirmar" },
    @{ Name = "delete earlier requests remain accepted after stop"; Action = "Delete"; Mode = "SecondDeleteDenied"; Count = 3; Stop = $true; Writes = 2; Reads = 5; Error = "errores o estados"; Output = @("Resultado ACCEPTED: 1 agentes.", "Resultado ERROR: 1 agentes.", "Resultado NOT_PROCESSED: 1 agentes.") },
    @{ Name = "delete does not perform forbidden verification"; Action = "Delete"; Mode = "VerifyForbidden"; Result = "ACCEPTED"; Writes = 1; Reads = 2; Waits = 0 },
    @{ Name = "delete timeout is uncertain without reconciliation"; Action = "Delete"; Mode = "TimeoutAfterApply"; Result = "REQUEST_UNCERTAIN"; Error = "errores o estados"; Writes = 1; Reads = 2; Waits = 0; Uncertain = $true },
    @{ Name = "delete timeout before apply remains uncertain"; Action = "Delete"; Mode = "TimeoutBeforeApply"; Result = "REQUEST_UNCERTAIN"; Error = "errores o estados"; Writes = 1; Reads = 2; Waits = 0; Uncertain = $true },
    @{ Name = "delete uncertain outcomes continue without StopOnError"; Action = "Delete"; Mode = "TimeoutBeforeApply"; Count = 2; Result = "REQUEST_UNCERTAIN"; Error = "errores o estados"; Writes = 2; Reads = 4; Waits = 0 },
    @{ Name = "delete uncertain server failure stops later requests"; Action = "Delete"; Mode = "ServerWriteFailure"; Count = 2; Stop = $true; Result = "REQUEST_UNCERTAIN"; Results = @{ "T_test-2" = "NOT_PROCESSED" }; Error = "errores o estados"; Writes = 1; Reads = 3; Waits = 0; Uncertain = $true },
    @{ Name = "delete WhatIf permits unblocked"; Action = "Delete"; WhatIf = $true; Result = "WHATIF"; Reads = 1; Prompts = 0; UnblockedSimulation = $true },
    @{ Name = "delete WhatIf blocked stays read-only"; Action = "Delete"; WhatIf = $true; Blocked = $true; Result = "WHATIF"; Reads = 1; Prompts = 0 },
    @{ Name = "delete permits unblocked state on recheck"; Action = "Delete"; Mode = "UnblockedBeforeDelete"; Blocked = $true; Result = "ACCEPTED"; Writes = 1 },
    @{ Name = "delete declined"; Action = "Delete"; Mode = "DeclineDelete"; Blocked = $true; Error = "palabra de confirmacion"; Result = "DECLINED" },
    @{ Name = "delete lowercase rejected"; Action = "Delete"; Mode = "LowercaseDelete"; Error = "palabra de confirmacion"; Result = "DECLINED" },
    @{ Name = "delete blocked package accepted"; Action = "Delete"; Blocked = $true; Result = "ACCEPTED"; Writes = 1 },
    @{ Name = "verify deletion from report read-only"; Action = "Delete"; VerifyOnly = $true; Scope = "CopilotPackages.Read.All"; Result = "CONFIRMED"; Reads = 6; Waits = 10; Prompts = 0; Progress = $true },
    @{ Name = "verify deletion batch from report"; Action = "Delete"; VerifyOnly = $true; Count = 2; Scope = "CopilotPackages.Read.All"; Result = "CONFIRMED"; Reads = 12; Waits = 10; Progress = $true },
    @{ Name = "verify deletion with read-only application context"; Action = "Delete"; VerifyOnly = $true; Mode = "AppOnly"; Scope = "CopilotPackages.Read.All"; Result = "CONFIRMED"; Reads = 6; Progress = $true },
    @{ Name = "verify previous verification report"; Action = "Delete"; VerifyOnly = $true; SourcePhase = "VERIFY"; SourceResult = "UNCONFIRMED"; Result = "CONFIRMED"; Reads = 6; Progress = $true },
    @{ Name = "verify report wrong tenant"; Action = "Delete"; VerifyOnly = $true; SourceTenant = "22222222-2222-2222-2222-222222222222"; Error = "tenant esperado"; NoAuth = $true },
    @{ Name = "verify report wrong action"; Action = "Delete"; VerifyOnly = $true; SourceAction = "Block"; Error = "tenant esperado"; NoAuth = $true },
    @{ Name = "verify report no deletion attempts"; Action = "Delete"; VerifyOnly = $true; SourceResult = "PLANNED"; SourcePhase = "PLAN"; Error = "no contiene agentes con intentos"; NoAuth = $true },
    @{ Name = "verify report invalid package"; Action = "Delete"; VerifyOnly = $true; SourcePackage = "T_bad/id"; Error = "PackageId validos"; NoAuth = $true },
    @{ Name = "verify report invalid schema"; Action = "Delete"; VerifyOnly = $true; BadReport = $true; Error = "columna requerida"; NoAuth = $true },
    @{ Name = "verify mode rejects Block"; Action = "Block"; VerifyOnly = $true; Error = "requiere -Action Delete"; NoAuth = $true },
    @{ Name = "verify mode rejects WhatIf"; Action = "Delete"; VerifyOnly = $true; WhatIf = $true; Error = "no admite -WhatIf"; NoAuth = $true }
)

try {
    $tokens = $null
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
    Assert-Test ($parseErrors.Count -eq 0) "Script has syntax errors."

    for ($index = 0; $index -lt $cases.Count; $index++) {
        $case = $cases[$index]
        $state.Clear()
        $state.Mode = if ($case.ContainsKey("Mode")) { $case.Mode } else { "Normal" }
        $state.Count = if ($case.ContainsKey("Count")) { $case.Count } else { 1 }
        $state.Scope = if ($case.ContainsKey("Scope")) { $case.Scope } else { "CopilotPackages.ReadWrite.All" }
        $state.OriginalRetry = if ($case.ContainsKey("InitialRetry")) { $case.InitialRetry } else { 3 }
        $state.OriginalTimeout = if ($case.ContainsKey("InitialTimeout")) { $case.InitialTimeout } else { 300 }
        $state.MaxRetry = $state.OriginalRetry
        $state.Timeout = $state.OriginalTimeout
        $state.ContextChanges = 0
        $state.AzureLookups = 0
        $state.AzureCalls = 0
        $state.AzureLogins = 0
        $state.ArmCalls = 0
        $state.AzureProfileId = if ($case.ContainsKey("AzureProfileId")) { $case.AzureProfileId } else { $expectedTenant }
        $state.AzureRoleQueries = 0
        $state.ExpectedFoundryScope = if ($case.ContainsKey("TargetScope")) { $case.TargetScope } else { $foundryProjectScope }
        $state.AzureAssignmentScope = if ($case.ContainsKey("AzureAssignmentScope")) { $case.AzureAssignmentScope } else { $foundryAccountScope }
        $state.Reads = 0
        $state.Connects = 0
        $state.Prompts = 0
        $state.ElapsedSeconds = 0
        $state.ExpectedWrites = if ($case.ContainsKey("Writes")) { $case.Writes } else { 0 }
        $state.Action = if ($case.ContainsKey("Action")) { $case.Action } else { "Block" }
        $state.VerifyOnly = $case.ContainsKey("VerifyOnly")
        $state.SkippedIds = @(if ($case.ContainsKey("SkippedIds")) { $case.SkippedIds })
        $state.VersionReads = @{}
        $state.Progress = [System.Collections.Generic.List[object]]::new()
        $state.RequestedScope = ""
        $state.Writes = [System.Collections.Generic.List[string]]::new()
        $state.DeleteRequestedIds = [System.Collections.Generic.HashSet[string]]::new()
        $state.Delays = [System.Collections.Generic.List[int]]::new()
        $state.PerPackageReads = @{}
        $state.Blocked = @{}
        $state.Platforms = @{}
        $state.CsvPlatforms = @{}
        $state.GraphType = if ($case.ContainsKey("GraphType")) { $case.GraphType } else { "custom" }
        $state.NamePrefix = if ($case.ContainsKey("NamePrefix")) { $case.NamePrefix } else { "Agent " }
        $state.Deleted = @{}
        $state.ReportFolder = Join-Path $testRoot "reports-$index"
        $invokedScriptPath = $scriptPath

        if ($case.ContainsKey("Standalone")) {
            $standaloneRoot = Join-Path $testRoot "standalone-$index"
            $null = New-Item -ItemType Directory -Path $standaloneRoot
            $invokedScriptPath = Join-Path $standaloneRoot "Invoke-Agent365FilteredAction.ps1"
            Copy-Item -LiteralPath $scriptPath -Destination $invokedScriptPath
            $state.ReportFolder = Join-Path $standaloneRoot "Results"
        }

        if ($case.ContainsKey("Nested")) {
            $state.ReportFolder = Join-Path $state.ReportFolder "missing\parents\audit"
        }

        if ($case.ContainsKey("FolderConflict")) {
            "Existing file must not be overwritten" | Set-Content -LiteralPath $state.ReportFolder
        }

        $csvPath = Join-Path $testRoot "input-$index.csv"
        $csvLines = @("Title ID,Name,Status,Publisher,Publisher Type,Platform,Entra agent ID,Foundry resource Id")

        for ($number = 1; $number -le $state.Count; $number++) {
            $packageId = "T_test-$number"
            $state.PerPackageReads[$packageId] = 0
            $state.Blocked[$packageId] = $case.ContainsKey("Blocked") -and $case.Blocked
            $state.Deleted[$packageId] = $state.VerifyOnly -and $state.Mode -ne "SlowDelete"
            $csvId = if ($case.ContainsKey("EmptyId")) { "" } else { $packageId }
            $entraId = if ($case.ContainsKey("EntraId")) { "33333333-3333-3333-3333-333333333333" } else { "" }
            $publisherType = if ($case.ContainsKey("PublisherType")) { $case.PublisherType } else { "LOB" }
            $platform = if ($case.ContainsKey("Platforms")) {
                $case.Platforms[$number - 1]
            }
            elseif ($case.ContainsKey("Platform")) {
                $case.Platform
            }
            else {
                "Copilot Studio"
            }
            $state.CsvPlatforms[$packageId] = $platform
            $state.Platforms[$packageId] = if ($case.ContainsKey("GraphPlatforms")) {
                $case.GraphPlatforms[$number - 1]
            }
            elseif ($case.ContainsKey("GraphPlatform")) {
                $case.GraphPlatform
            }
            else {
                $platform
            }
            $foundryResourceId = if ($case.ContainsKey("FoundryResourceId")) {
                $case.FoundryResourceId
            }
            elseif ($platform.Trim() -in @("Foundry", "Microsoft Foundry")) {
                "$foundryProjectScope/agents/test-$number"
            }
            else {
                ""
            }
            $csvLines += "$csvId,$($state.NamePrefix)$number,Available,Test,$publisherType,$platform,$entraId,$foundryResourceId"
        }

        $csvLines | Set-Content -LiteralPath $csvPath -Encoding utf8
        $arguments = @{
            CsvPath = $csvPath
            TenantId = $expectedTenant
            Action = $(if ($case.ContainsKey("Action")) { $case.Action } else { "Block" })
            ReportFolder = $state.ReportFolder
            Confirm = $false
        }

        if ($case.ContainsKey("WhatIf")) { $arguments.WhatIf = $true }
        if ($case.ContainsKey("SkipName")) { $arguments.SkipNameValidation = $true }
        if ($case.ContainsKey("Stop")) { $arguments.StopOnError = $true }
        if ($arguments.Action -eq "Delete") { $arguments.ConfirmDelete = $true }
        if ($state.VerifyOnly) {
            $sourcePath = Join-Path $testRoot "previous-$index.csv"
            $sourceEvent = [pscustomobject]@{
                RunId = [guid]::NewGuid().ToString()
                TenantId = $(if ($case.ContainsKey("SourceTenant")) { $case.SourceTenant } else { $expectedTenant })
                PackageId = $(if ($case.ContainsKey("SourcePackage")) { $case.SourcePackage } else { "T_test-1" })
                CsvName = "Agent 1"
                Action = $(if ($case.ContainsKey("SourceAction")) { $case.SourceAction } else { "Delete" })
                Phase = $(if ($case.ContainsKey("SourcePhase")) { $case.SourcePhase } else { "EXECUTE" })
                Result = $(if ($case.ContainsKey("SourceResult")) { $case.SourceResult } else { "ACCEPTED" })
            }
            if ($case.ContainsKey("BadReport")) {
                $sourceEvent.PSObject.Properties.Remove("TenantId")
            }
            if ($case.ContainsKey("SourcePlatform")) {
                $sourceEvent | Add-Member -NotePropertyName CsvPlatform -NotePropertyValue $case.SourcePlatform
            }
            $sourceEntries = @(
                $sourceEvent
                if ($case.ContainsKey("SourcePlatformAlternate")) {
                    $contradictoryEvent = $sourceEvent.PSObject.Copy()
                    $contradictoryEvent.CsvPlatform = $case.SourcePlatformAlternate
                    $contradictoryEvent
                }
                for ($number = 2; $number -le $state.Count; $number++) {
                    $otherEvent = $sourceEvent.PSObject.Copy()
                    $otherEvent.PackageId = "T_test-$number"
                    $otherEvent.CsvName = "Agent $number"
                    $otherEvent
                }
            )
            $sourceEntries | Microsoft.PowerShell.Utility\Export-Csv -LiteralPath $sourcePath
            $arguments.Remove("CsvPath")
            $arguments.Remove("ConfirmDelete")
            $arguments.VerifyDeleteOnly = $true
            $arguments.DeleteReportPath = $sourcePath
        }
        if ($case.ContainsKey("Standalone")) { $arguments.Remove("ReportFolder") }
        $caught = $null
        $locationChanged = $false
        $consolePath = Join-Path $testRoot "console-$index.txt"

        try {
            if ($case.ContainsKey("Standalone")) {
                Push-Location -LiteralPath $testRoot
                $locationChanged = $true
            }

            & $invokedScriptPath @arguments *> $consolePath
        }
        catch {
            $caught = $_
        }
        finally {
            if ($locationChanged) {
                Pop-Location
            }
        }

        try {
            if ($case.ContainsKey("Error")) {
                Assert-Test ($null -ne $caught -and $caught.Exception.Message -match $case.Error) "Unexpected error: $caught"
            }
            elseif ($null -ne $caught) {
                throw $caught
            }

            if ($case.ContainsKey("Output")) {
                $consoleOutput = Get-Content -LiteralPath $consolePath -Raw
                foreach ($expectedOutput in $case.Output) {
                    Assert-Test ($consoleOutput.Contains($expectedOutput)) "Missing console count: $expectedOutput"
                }
            }

            if ($case.ContainsKey("PlatformWarning")) {
                $consoleOutput = Get-Content -LiteralPath $consolePath -Raw
                $warningIndex = $consoleOutput.IndexOf("Eliminacion fuera del alcance de soporte del script:")
                Assert-Test (($warningIndex -ge 0) -eq $case.PlatformWarning) "Unexpected deletion platform warning."
                if ($case.PlatformWarning) {
                    Assert-Test ($warningIndex -lt $consoleOutput.IndexOf("Prerrequisitos validados.")) "Platform warning was not shown during initialization."
                    Assert-Test ($consoleOutput.Contains("Delete omite estas plataformas, incluso con -WhatIf.")) "Platform warning did not explain deletion exclusions."
                }
            }

            $expectedWrites = if ($case.ContainsKey("Writes")) { $case.Writes } else { 0 }
            Assert-Test ($state.Writes.Count -eq $expectedWrites) "Expected $expectedWrites write(s), got $($state.Writes.Count)."
            if ($state.Action -eq "Delete" -and -not $state.VerifyOnly) {
                Assert-Test ($state.Progress.Count -eq 0) "Delete started automatic verification progress."
            }
            Assert-Test ($state.MaxRetry -eq $state.OriginalRetry -and $state.Timeout -eq $state.OriginalTimeout) "SDK context was not restored."
            $expectedContextChanges = if (
                ($state.Reads -gt 0 -or $state.Writes.Count -gt 0 -or $state.AzureLookups -gt 0) -and
                ($state.OriginalRetry -ne 0 -or $state.OriginalTimeout -ne 60)
            ) { 2 } else { 0 }
            Assert-Test ($state.ContextChanges -eq $expectedContextChanges) "SDK request settings were not configured and restored once per execution."
            if ($case.ContainsKey("AzureCalls")) {
                Assert-Test ($state.AzureCalls -eq $case.AzureCalls) "Operations matrix made additional Azure requests."
            }
            if ($case.ContainsKey("AzureLogins")) {
                Assert-Test ($state.AzureLogins -eq $case.AzureLogins) "Azure authentication was not reused or was repeated."
            }
            if ($case.ContainsKey("ArmCalls")) {
                Assert-Test ($state.ArmCalls -eq $case.ArmCalls) "ARM performed an unsafe or unexpected page request."
            }
            $foundryRows = @($state.CsvPlatforms.Values | Where-Object { $_.Trim() -in @("Foundry", "Microsoft Foundry") })
            if ($state.VerifyOnly -or $state.Action -notin @("Validate", "Delete") -or $foundryRows.Count -eq 0) {
                Assert-Test ($state.AzureCalls -eq 0) "Azure RBAC was checked for an operation that does not require it."
            }

            if ($case.ContainsKey("Standalone")) {
                Assert-Test (-not (Test-Path -LiteralPath (Join-Path $testRoot "Results"))) "Default reports depend on the caller's working directory."
            }

            if ($case.ContainsKey("FolderConflict")) {
                Assert-Test ((Get-Content -LiteralPath $state.ReportFolder -Raw).Trim() -eq "Existing file must not be overwritten") "Output folder conflict overwrote the existing file."
            }

            if ($case.ContainsKey("Reads")) {
                Assert-Test ($state.Reads -eq $case.Reads) "Unexpected read count: $($state.Reads)."
            }

            if ($case.ContainsKey("Prompts")) {
                Assert-Test ($state.Prompts -eq $case.Prompts) "Unexpected delete confirmation prompt."
            }

            if ($case.ContainsKey("Delay")) {
                Assert-Test ($state.Delays.Contains($case.Delay)) "Retry-After was not respected."
            }

            if ($case.ContainsKey("Waits")) {
                Assert-Test ($state.Delays.Count -eq $case.Waits) "Unexpected verification wait count."
            }

            if ($case.ContainsKey("Progress")) {
                Assert-Test ($state.Progress.Count -gt 1) "Missing batch verification progress."
                Assert-Test ($state.Progress[-1].Completed) "Batch progress was not cleared."
                Assert-Test ($state.Progress[0].Status.Contains("Tiempo: 0/300 s")) "Batch timer did not start after submissions."
                Assert-Test ($state.Progress[0].Status.Contains("Intentos GET: 0")) "Missing initial verification attempt count."
            }
            elseif ($state.ExpectedWrites -eq 0) {
                Assert-Test ($state.Progress.Count -eq 0) "Read-only or declined run started deletion progress."
            }

            if ($case.ContainsKey("NoAuth")) {
                Assert-Test ($state.Connects -eq 0 -and $state.Reads -eq 0) "Invalid local CSV reached Graph."
                Assert-Test (-not (Test-Path -LiteralPath $state.ReportFolder)) "Invalid local CSV created a report."
            }

            if ($case.ContainsKey("Untouched")) {
                $report = @(Get-ChildItem -LiteralPath $state.ReportFolder -Filter "*.csv")[0]
                $untouched = @(Microsoft.PowerShell.Utility\Import-Csv -LiteralPath $report.FullName |
                    Where-Object PackageId -eq "T_test-2")[-1]
                Assert-Test ($untouched.Result -eq "NOT_PROCESSED") "Untouched package was not recorded."
            }

            if ($state.Mode -eq "AutoConnect") {
                Assert-Test ($state.Connects -eq 1 -and $state.RequestedScope -eq $state.Scope) "Wrong authentication scope."
            }
            elseif ($state.Mode -ne "NoContext") {
                Assert-Test ($state.Connects -eq 0) "An existing Graph session triggered automatic authentication."
            }

            if ($case.ContainsKey("Result")) {
                $reports = @(Get-ChildItem -LiteralPath $state.ReportFolder -Filter "*.csv")
                Assert-Test ($reports.Count -eq 1) "Report missing or duplicated."
                $events = @(Microsoft.PowerShell.Utility\Import-Csv -LiteralPath $reports[0].FullName)
                if ($case.ContainsKey("RbacEvents")) {
                    $rbacEvents = @($events | Where-Object Result -eq "RBAC_OK")
                    Assert-Test ($rbacEvents.Count -eq $case.RbacEvents) "RBAC evidence was missing or recorded despite failed validation."
                    foreach ($rbacEvent in $rbacEvents) {
                        Assert-Test ($rbacEvent.Message.Contains($azureUserId) -and $rbacEvent.Message.Contains($state.ExpectedFoundryScope)) "RBAC evidence lost the user or management scope."
                    }
                    if ($case.ContainsKey("Error")) {
                        $rbacErrors = @($events | Where-Object Result -eq "ERROR")
                        Assert-Test ($rbacErrors.Count -gt 0) "RBAC failure was not audited."
                        foreach ($rbacError in $rbacErrors) {
                            Assert-Test ($rbacError.Message.Contains("requiere Foundry Owner")) "RBAC failure did not explain the missing verifiable role."
                        }
                    }
                }
                $lastEvents = @($events | Group-Object PackageId | ForEach-Object { $_.Group[-1] })
                foreach ($event in $lastEvents) {
                    $expectedResult = if ($case.ContainsKey("Results") -and $case.Results.ContainsKey($event.PackageId)) {
                        $case.Results[$event.PackageId]
                    }
                    elseif ($event.PackageId -in $state.SkippedIds) { "SKIPPED_PLATFORM" } else { $case.Result }
                    Assert-Test ($event.Result -eq $expectedResult) "Wrong final audit result for $($event.PackageId)."
                }
                $processedLastEvents = @($lastEvents | Where-Object PackageId -NotIn $state.SkippedIds)
                foreach ($packageId in $state.SkippedIds) {
                    Assert-Test ($state.PerPackageReads[$packageId] -eq 0) "An excluded agent was queried."
                    $skippedEvents = @($events | Where-Object PackageId -eq $packageId)
                    Assert-Test ($skippedEvents[-1].Result -eq "SKIPPED_PLATFORM") "An excluded agent was not audited."
                    Assert-Test (@($skippedEvents | Where-Object Phase -in @("EXECUTE", "VERIFY")).Count -eq 0) "An excluded agent reached execution or verification."
                }
                Assert-Test (@($events | Where-Object TenantId -ne $expectedTenant).Count -eq 0) "Wrong tenant in audit."
                Assert-Test (-not [string]::IsNullOrWhiteSpace($events[0].RunId)) "Missing RunId."

                $consoleOutput = Get-Content -LiteralPath $consolePath -Raw
                if ($case.ContainsKey("MatrixWrite")) {
                    Assert-Test ($consoleOutput.Contains("RBAC Microsoft 365: no verificado")) "OAuth scopes were presented as verified Microsoft 365 RBAC."
                    $matrix = [regex]::Match($consoleOutput,
                        '(?ms)^Operaciones segun sesion validada y politica del script\r?\n.*?^[ \t]*Plataforma[ \t]+Validate[ \t]+Block[ \t]+Unblock[ \t]+Delete[ \t]*\r?\n[ \t-]+\r?\n(?<rows>.*?)(?:\r?\n[ \t]*\r?\n|\z)')
                    Assert-Test $matrix.Success "Missing operations matrix."
                    $rows = $matrix.Groups["rows"].Value
                    $mutation = [regex]::Escape($case.MatrixWrite)
                    foreach ($platform in @("Agent Builder", "Copilot Studio")) {
                        Assert-Test ([regex]::IsMatch($rows, "(?m)^[ \t]*$platform[ \t]+Lectura[ \t]+$mutation[ \t]+$mutation[ \t]+$mutation[ \t]*\r?$")) "Wrong capabilities for $platform."
                    }
                    $foundryRead = [regex]::Escape($case.MatrixFoundryRead)
                    $foundryDelete = [regex]::Escape($case.MatrixFoundryDelete)
                    Assert-Test ([regex]::IsMatch($rows, "(?m)^[ \t]*Foundry[ \t]+$foundryRead[ \t]+$mutation[ \t]+Omitido[ \t]+$foundryDelete[ \t]*\r?$")) "Foundry capabilities do not reflect the verified RBAC or platform policy."
                    Assert-Test (@($rows -split '\r?\n' | Where-Object Length -gt 80).Count -eq 0) "Operations matrix exceeds 80 columns."
                    if ($case.ContainsKey("Error")) {
                        Assert-Test ($consoleOutput.Contains("Lote con errores de prevalidacion: no ejecutar cambios.")) "Matrix concealed the failed batch preflight."
                    }
                }
                $summaryOutput = $consoleOutput.Substring($consoleOutput.LastIndexOf("Reporte incremental de "))
                $summaryTable = [regex]::Match(
                    $summaryOutput,
                    '(?ms)^[ \t]*Agente[ \t]+Resultado[ \t]+HTTP[ \t]*\r?\n[ \t-]+\r?\n(?<rows>.*?)(?:\r?\n[ \t]*\r?\n|\z)'
                )
                Assert-Test $summaryTable.Success "Missing compact result table."
                $tableLines = @($summaryTable.Value -split '\r?\n')
                Assert-Test (@($tableLines | Where-Object Length -gt 80).Count -eq 0) "Result table exceeds 80 columns."
                Assert-Test (-not $summaryTable.Value.Contains([string][char]0x2026)) "Result table truncated a value."
                $agentCells = ($summaryTable.Groups["rows"].Value -split '\r?\n' |
                    ForEach-Object { $_.PadRight(38).Substring(0, 38).Trim() }) -join ""
                foreach ($event in $lastEvents) {
                    $expectedName = if ($event.GraphName) { $event.GraphName } else { $event.CsvName }
                    Assert-Test ($agentCells.Replace(" ", "").Contains($expectedName.Replace(" ", ""))) "Result table lost the agent name."
                    Assert-Test ($summaryTable.Value.Contains($event.PackageId)) "Result table lost the package ID."
                    if ($event.Result -in @("ERROR", "UNCONFIRMED", "REQUEST_UNCERTAIN")) {
                        Assert-Test ($summaryOutput.Contains($event.Message)) "Error details were truncated or omitted."
                    }
                }

                if ($case.ContainsKey("UnblockedSimulation")) {
                    Assert-Test ($lastEvents[0].CurrentStatus -eq "Unblocked") "Simulation did not report the actual unblocked state."
                }

                if ($case.ContainsKey("EntraWarning")) {
                    Assert-Test (@($events | Where-Object Message -like "*Graph no devolvio agentIdentityId*").Count -gt 0) "Missing Entra identity warning was not persisted."

                    if ($expectedWrites -gt 0) {
                        Assert-Test (@($events | Where-Object Result -eq "IDENTITY_WARNING").Count -gt 0) "Missing Entra identity was not audited before writing."
                    }
                }

                if ($case.ContainsKey("Uncertain")) {
                    Assert-Test (@($events | Where-Object Result -eq "REQUEST_UNCERTAIN").Count -eq 1) "Uncertain write was not recorded."
                }
                if ($state.Mode -eq "WriteAuthCancelled") {
                    Assert-Test (@($events | Where-Object Result -in @("REQUEST_UNCERTAIN", "ACCEPTED")).Count -eq 0) "Authentication failure was treated as a submitted mutation."
                }

                if ($case.Result -eq "CONFIRMED") {
                    $lastEvent = $processedLastEvents[0]
                    Assert-Test ($lastEvent.HttpStatus -in @("200", "404")) "Verification did not capture the actual HTTP code."
                    Assert-Test (-not [string]::IsNullOrWhiteSpace($lastEvent.RequestId)) "Missing Graph request ID."
                }
                if ($state.Action -eq "Delete") {
                    if (-not $state.VerifyOnly) {
                        Assert-Test (@($events | Where-Object Phase -eq "VERIFY").Count -eq 0) "Delete recorded automatic verification."
                        foreach ($accepted in @($lastEvents | Where-Object Result -eq "ACCEPTED")) {
                            Assert-Test ($accepted.HttpStatus -eq "204" -and $accepted.RequestId) "Accepted DELETE lost its response diagnostics."
                            Assert-Test ($accepted.Message.Contains("No se verificara")) "Accepted DELETE was presented as verified."
                        }
                    }
                    foreach ($event in $events) {
                        $expectedPlatform = if ($state.VerifyOnly) {
                            if ($case.ContainsKey("ExpectedReportPlatform")) { $case.ExpectedReportPlatform } else { "" }
                        }
                        else {
                            $state.CsvPlatforms[$event.PackageId]
                        }
                        Assert-Test ($event.CsvPlatform -ceq $expectedPlatform) "Original CSV platform was not preserved in the deletion report."
                    }
                    $observations = @($events | Where-Object Result -in @("OBSERVED_ABSENT", "OBSERVED_PRESENT", "VERIFICATION_ERROR"))
                    if ($case.Result -in @("CONFIRMED", "UNCONFIRMED")) {
                        Assert-Test ($observations.Count -gt 0) "Missing per-query deletion audit."
                        foreach ($observation in $observations) {
                            Assert-Test ($observation.ApiVersion -in @("v1.0", "beta")) "Missing observation API version."
                            Assert-Test ([int]$observation.VerificationAttempt -gt 0 -and [int]$observation.VerificationRound -gt 0) "Missing query attempt or round."
                        }
                    }
                    if ($case.Result -eq "CONFIRMED") {
                        foreach ($lastEvent in $processedLastEvents) {
                            Assert-Test ($lastEvent.Consecutive404 -eq "3") "Absence confirmed before three consecutive rounds."
                            $agentObservations = @($observations | Where-Object PackageId -eq $lastEvent.PackageId)
                            foreach ($version in @("v1.0", "beta")) {
                                $lastThree = @($agentObservations | Where-Object ApiVersion -eq $version | Select-Object -Last 3)
                                Assert-Test ($lastThree.Count -eq 3 -and @($lastThree | Where-Object HttpStatus -ne "404").Count -eq 0) "Absence not corroborated in both versions."
                            }
                        }
                    }
                    if ($case.ContainsKey("Discrepancy")) {
                        Assert-Test (@($events | Where-Object Result -eq "API_DISCREPANCY").Count -gt 0) "Missing API discrepancy audit."
                        Assert-Test ($lastEvents[0].CurrentStatus -eq "ApiDiscrepancy") "Version mismatch was not retained."
                    }
                    if ($state.VerifyOnly) {
                        Assert-Test ($state.Writes.Count -eq 0 -and $state.Prompts -eq 0) "Verify-only mode attempted a mutation."
                        Assert-Test ($events[0].SourceReport -eq $sourcePath) "Missing source report lineage."
                    }
                }
            }

            Write-Output "PASS: $($case.Name)"
        }
        catch {
            $failures.Add("$($case.Name): $($_.Exception.Message)")
            Write-Warning $failures[-1]
        }
    }
}
finally {
    Get-ChildItem -LiteralPath $testRoot -File -Recurse | Remove-Item -Force
    Get-ChildItem -LiteralPath $testRoot -Directory -Recurse |
        Sort-Object { $_.FullName.Length } -Descending |
        Remove-Item -Force
    Remove-Item -LiteralPath $testRoot -Force
}

if ($failures.Count -gt 0) {
    throw "$($failures.Count) test(s) failed: $($failures -join '; ')"
}

Write-Output "$($cases.Count) isolated tests passed. No real Graph requests or authentication."
