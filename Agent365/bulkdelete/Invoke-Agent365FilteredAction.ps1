#requires -Version 7.2

<#
.SYNOPSIS
Valida, bloquea, desbloquea o elimina los agentes incluidos en un
CSV exportado desde Microsoft 365 admin center > Agents > Registry.

.DESCRIPTION
El script utiliza la columna "Title ID" del export como package ID
para Microsoft Graph:

  /copilot/admin/catalog/packages/{id}

Controles incluidos:
- Valida el CSV antes de autenticar y exige el tenant esperado.
- Valida todos los paquetes antes de modificar cualquiera.
- No modifica agentes que no estén en el CSV.
- Rechaza Title ID vacíos o duplicados.
- Valida el prefijo T_.
- Consulta cada package antes de mutarlo.
- Compara el Name del CSV con el package actual.
- Advierte si Graph omite la identidad Entra; rechaza identidades diferentes.
- Permite Validate, Block, Unblock y Delete.
- Soporta -WhatIf.
- DELETE requiere -ConfirmDelete.
- DELETE requiere que el usuario escriba la palabra DELETE como confirmación.
- DELETE no requiere bloqueo previo del paquete.
- Persiste un reporte incremental, incluso con -WhatIf.
- Verifica el estado despues de Block y Unblock; Delete no tiene verificacion posterior automatica.
- Reintenta solo lecturas transitorias, nunca escrituras.
- No elimina la identidad Entra.
- No utiliza "Entra agent ID" como identificador del package.

.NOTES
AVISO: Este es un script de prueba, no una solucion certificada para
produccion. Se proporciona tal cual, sin garantias de funcionamiento
o idoneidad para un entorno especifico.

Debe probarse y validarse en un entorno controlado de no produccion
antes de implementarlo o ejecutarlo en produccion. Valide permisos,
tenant, identificadores y resultados con agentes de prueba.
Validate y -WhatIf no sustituyen las pruebas reales en no produccion.

Las acciones pueden afectar la disponibilidad de los agentes y no
incluyen rollback automatico. Antes de usarlo en produccion, obtenga
las aprobaciones de cambio y defina un plan de recuperacion.
La evaluacion del riesgo y la autorizacion de uso corresponden a
quien lo implementa.

Las operaciones administrativas de Agent 365 utilizadas en este
script pueden estar disponibles mediante Microsoft Graph beta y su
contrato puede cambiar.

Indique siempre -TenantId con el GUID del tenant esperado.
Validate y VerifyDeleteOnly solicitan CopilotPackages.Read.All; las escrituras requieren
CopilotPackages.ReadWrite.All y autenticacion Delegated.
Con -WhatIf no se modifican agentes, pero se escribe el reporte.
La carpeta Results se crea junto al script si no existe.
ReportFolder permite otra ruta; sus carpetas faltantes se crean.

Delete conserva una ruta del script original cuya disponibilidad
no se confirma en el indice publico actual. No asuma soporte para
produccion. Delete registra la respuesta, sin comprobar ausencia despues del envio.
VerifyDeleteOnly permite verificar explicitamente desde DeleteReportPath sin escrituras:
exige tres rondas consecutivas con HTTP 404 en v1.0 y beta para corroborar
ausencia del catalogo, no purga.

Ejecute primero:
  -Action Validate

Después:
  -Action Block -WhatIf

Después:
  -Action Block

Para eliminar, simule primero:
  -Action Delete -ConfirmDelete -WhatIf

Delete no requiere ejecutar Block previamente.
#>

[CmdletBinding(
    DefaultParameterSetName = "Execute",
    SupportsShouldProcess = $true,
    ConfirmImpact = "High"
)]
param(
    [Parameter(Mandatory, ParameterSetName = "Execute")]
    [ValidateScript({
        if (-not (Test-Path -LiteralPath $_ -PathType Leaf)) {
            throw "No existe el archivo: $_"
        }

        return $true
    })]
    [string]$CsvPath,

    [Parameter(Mandatory, ParameterSetName = "VerifyDelete")]
    [switch]$VerifyDeleteOnly,

    [Parameter(Mandatory, ParameterSetName = "VerifyDelete")]
    [ValidateScript({
        if (-not (Test-Path -LiteralPath $_ -PathType Leaf)) {
            throw "No existe el reporte: $_"
        }
        return $true
    })]
    [string]$DeleteReportPath,

    [Parameter(Mandatory)]
    [ValidateScript({
        if ($_ -eq [guid]::Empty) {
            throw "TenantId no puede ser el GUID vacio."
        }

        return $true
    })]
    [guid]$TenantId,

    [Parameter(Mandatory)]
    [ValidateSet(
        "Validate",
        "Block",
        "Unblock",
        "Delete"
    )]
    [string]$Action,

    [ValidateSet("v1.0", "beta")]
    [string]$ReadApiVersion = "v1.0",

    [ValidateSet("v1.0", "beta")]
    [string]$WriteApiVersion = "beta",

    [Parameter(ParameterSetName = "Execute")]
    [switch]$ConfirmDelete,

    [switch]$AllowAnyInputCount,

    [switch]$SkipNameValidation,

    [switch]$StopOnError,

    [ValidateNotNullOrEmpty()]
    [string]$ReportFolder = (Join-Path $PSScriptRoot "Results")
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$graphAuthenticationState = @{ Failure = $null }
$azureAuthenticationState = @{ LoginAttempted = $false; Failure = $null }

$IdColumn = "Title ID"
$NameColumn = "Name"

function Get-ObjectPropertyValue {
    param(
        [Parameter(Mandatory)]
        [object]$InputObject,

        [Parameter(Mandatory)]
        [string]$PropertyName
    )

    $property = $InputObject.PSObject.Properties[$PropertyName]

    if ($null -eq $property) {
        return $null
    }

    return $property.Value
}

function ConvertTo-CleanString {
    param(
        [AllowNull()]
        [object]$Value
    )

    if ($null -eq $Value) {
        return ""
    }

    return ([string]$Value).Trim()
}

function ConvertTo-CanonicalPlatform {
    param([string]$Value)

    $platform = ConvertTo-CleanString $Value
    if ($platform -eq "Agent Builder in Microsoft 365 Copilot") {
        return "Microsoft 365 Copilot Agent Builder"
    }
    if ($platform -eq "Microsoft Foundry") {
        return "Foundry"
    }

    return $platform
}

function Test-DeletePlatform {
    param([string]$Platform)

    return (ConvertTo-CanonicalPlatform $Platform) -in @(
        "Copilot Studio", "Microsoft 365 Copilot Agent Builder", "Foundry"
    )
}

function Test-UnblockPlatform {
    param([string]$Platform)

    return (ConvertTo-CanonicalPlatform $Platform) -ne "Foundry"
}

function Get-FoundryRbacScope {
    param([Parameter(Mandatory)][object]$Row)

    $resourceId = ConvertTo-CleanString (
        Get-ObjectPropertyValue -InputObject $Row -PropertyName "FoundryResourceId"
    )
    $pattern = '^(/subscriptions/(?<SubscriptionId>[0-9a-f-]{36})/resourceGroups/[^/?#\s\\]+/providers/Microsoft\.CognitiveServices/accounts/[^/?#\s\\]+(?:/projects/[^/?#\s\\]+)?)(?:/agents/[^/?#\s\\]+)?/?$'
    $subscriptionId = [guid]::Empty

    if (
        $resourceId -notmatch $pattern -or
        -not [guid]::TryParse($Matches.SubscriptionId, [ref]$subscriptionId)
    ) {
        throw "Foundry '$($Row.PackageId)' requiere 'Foundry resource Id' con un ARM ID valido de cuenta, proyecto o agente para validar RBAC."
    }

    $scope = $Matches[1]
    if ($resourceId -match "/agents/" -and $scope -notmatch "/projects/") {
        throw "El ARM ID de Foundry '$($Row.PackageId)' debe identificar el proyecto al que pertenece el agente."
    }

    # El ambito de agente solo autoriza acceso a su endpoint, no gestion del proyecto.
    return [pscustomobject]@{
        Scope = $scope
        SubscriptionId = $subscriptionId.ToString()
    }
}

function Connect-AzureCliForGraph {
    if ($azureAuthenticationState.LoginAttempted) {
        throw "Ya se intento autenticar Azure CLI en esta ejecucion. No se repetira el inicio de sesion."
    }
    $azureAuthenticationState.LoginAttempted = $true
    $context = Get-MgContext
    $graphAccount = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $context -PropertyName "Account")
    Write-Host "Autenticando Azure en el tenant $TenantId. Use la misma cuenta de Graph: $graphAccount."
    Write-Host "No se enumeraran ni seleccionaran suscripciones; se reutilizaran las credenciales Azure disponibles."
    try {
        $null = Invoke-AzureCliJson -Arguments @("login", "--tenant", $TenantId.ToString(), "--skip-subscription-discovery")
        $account = Invoke-AzureCliJson -Arguments @("account", "show")
        $user = Get-ObjectPropertyValue -InputObject $account -PropertyName "user"
        $azureAccount = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $user -PropertyName "name")
        if (
            (Get-ObjectPropertyValue -InputObject $account -PropertyName "tenantId") -ne $TenantId.ToString() -or
            (Get-ObjectPropertyValue -InputObject $account -PropertyName "environmentName") -ne "AzureCloud" -or
            (Get-ObjectPropertyValue -InputObject $user -PropertyName "type") -ne "user" -or
            $azureAccount -ne $graphAccount
        ) {
            throw "La cuenta Azure CLI '$azureAccount' o su tenant/nube no coincide con la cuenta Graph '$graphAccount' y el tenant $TenantId despues de autenticar."
        }
    }
    catch {
        $azureAuthenticationState.Failure = $_.Exception.Message
        throw
    }
}

function Invoke-AzureCliJson {
    param([Parameter(Mandatory)][string[]]$Arguments)

    if ($azureAuthenticationState.Failure) {
        throw "La autenticacion Azure CLI ya fallo: $($azureAuthenticationState.Failure). No se repetira el inicio de sesion."
    }
    $command = Get-Command -Name az -ErrorAction SilentlyContinue
    if ($null -eq $command) {
        throw "Falta Azure CLI (az) para validar Foundry Owner. Instale una version que soporte az login --skip-subscription-discovery."
    }

    $output = @(& $command.Source @Arguments --output json --only-show-errors 2>&1)
    if ($LASTEXITCODE -ne 0) {
        $detail = $output -join [Environment]::NewLine
        $loginRequired = $detail -match "(?i)Please run ['`"]az login|AADSTS(50076|50079|70043|700082)"
        if ($Arguments[0] -ne "login" -and $loginRequired -and -not $azureAuthenticationState.LoginAttempted) {
            Write-Warning "Azure CLI requiere autenticacion: $detail"
            Connect-AzureCliForGraph
            return Invoke-AzureCliJson -Arguments $Arguments
        }
        throw "No se pudo comprobar RBAC con Azure CLI: $detail. Revise la sesion de az, el ambito ARM y sus permisos de consulta. No se asignan roles ni se selecciona una suscripcion."
    }

    if ($output.Count -eq 0) {
        throw "Azure CLI no devolvio datos para comprobar RBAC."
    }

    try {
        return ($output -join [Environment]::NewLine) | ConvertFrom-Json -Depth 32
    }
    catch {
        throw "Azure CLI devolvio una respuesta JSON invalida para comprobar RBAC: $($_.Exception.Message)"
    }
}

function Get-FoundryRoleAssignments {
    param(
        [Parameter(Mandatory)][string]$Scope,
        [Parameter(Mandatory)][guid]$PrincipalId
    )

    $resource = "https://management.azure.com/"
    $tokenInfo = Invoke-AzureCliJson -Arguments @(
        "account", "get-access-token", "--tenant", $TenantId.ToString(), "--resource", $resource
    )
    $accessToken = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $tokenInfo -PropertyName "accessToken")
    if (
        -not $accessToken -or
        (Get-ObjectPropertyValue -InputObject $tokenInfo -PropertyName "tokenType") -ne "Bearer" -or
        (Get-ObjectPropertyValue -InputObject $tokenInfo -PropertyName "tenant") -ne $TenantId.ToString()
    ) {
        throw "Azure CLI no devolvio un token ARM Bearer valido para el tenant esperado."
    }
    $headers = @{ Authorization = "Bearer $accessToken" }
    $route = "$Scope/providers/Microsoft.Authorization/roleAssignments"
    $filter = "atScope() and assignedTo('$PrincipalId')"
    $requestUri = "${resource}$($route.TrimStart('/'))?api-version=2022-04-01&`$filter=$([uri]::EscapeDataString($filter))"
    $visited = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    while ($requestUri) {
        $uri = $null
        if (
            -not [uri]::TryCreate($requestUri, [UriKind]::Absolute, [ref]$uri) -or
            $uri.Scheme -ne "https" -or $uri.Host -ne "management.azure.com" -or $uri.Port -ne 443 -or
            $uri.UserInfo -or $uri.Fragment -or $uri.AbsolutePath -ne $route
        ) {
            throw "ARM devolvio una URL de paginacion RBAC fuera del endpoint y ambito permitidos."
        }
        $query = [System.Web.HttpUtility]::ParseQueryString($uri.Query)
        if (
            $query["api-version"] -ne "2022-04-01" -or $query['$filter'] -cne $filter -or
            ($query["tenantId"] -and $query["tenantId"] -ne $TenantId.ToString())
        ) {
            throw "ARM devolvio una URL de paginacion RBAC con version, usuario o tenant diferentes."
        }
        if (-not $visited.Add($requestUri)) {
            throw "ARM devolvio una URL de paginacion RBAC repetida. No se puede completar la comprobacion."
        }

        try {
            $page = Invoke-RestMethod -Method GET -Uri $uri.AbsoluteUri -Headers $headers `
                -TimeoutSec 60 -MaximumRedirection 0 -ErrorAction Stop
        }
        catch {
            $status = Get-HttpStatusCode -ErrorRecord $_
            $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            $failure = [System.InvalidOperationException]::new(
                "No se pudo consultar RBAC directamente en ARM (HTTP $status). Revise el ambito ARM y Microsoft.Authorization/roleAssignments/read. Detalle: $detail"
            )
            if ($null -ne $status) {
                $failure.Data["HttpStatus"] = $status
            }
            throw $failure
        }
        $values = $page.PSObject.Properties["value"]
        if ($null -eq $values -or $values.Value -isnot [array]) {
            throw "ARM devolvio una lista de asignaciones RBAC invalida: falta el array value."
        }
        foreach ($assignment in $values.Value) {
            $properties = Get-ObjectPropertyValue -InputObject $assignment -PropertyName "properties"
            if ($null -eq $properties -or $properties -isnot [pscustomobject]) {
                throw "ARM devolvio una asignacion RBAC invalida: falta el objeto properties."
            }
            $properties
        }
        $requestUri = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $page -PropertyName "nextLink")
    }
}

function Assert-FoundryOwner {
    param([Parameter(Mandatory)][object]$Row)

    $scopeInfo = Get-FoundryRbacScope -Row $Row
    $graphContext = Get-MgContext
    $graphAccount = ConvertTo-CleanString (
        Get-ObjectPropertyValue -InputObject $graphContext -PropertyName "Account"
    )
    $graphTenant = ConvertTo-CleanString (
        Get-ObjectPropertyValue -InputObject $graphContext -PropertyName "TenantId"
    )
    $authType = Get-ObjectPropertyValue -InputObject $graphContext -PropertyName "AuthType"
    if ($authType -ne "Delegated" -or -not $graphAccount -or $graphTenant -ne $TenantId.ToString()) {
        throw "La validacion RBAC de Foundry requiere una sesion Graph Delegated con cuenta identificada en el tenant esperado."
    }

    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $account = Invoke-AzureCliJson -Arguments @("account", "show")
        $azureTenant = ConvertTo-CleanString (
            Get-ObjectPropertyValue -InputObject $account -PropertyName "tenantId"
        )
        $environment = Get-ObjectPropertyValue -InputObject $account -PropertyName "environmentName"
        $user = Get-ObjectPropertyValue -InputObject $account -PropertyName "user"
        $azureAccount = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $user -PropertyName "name")
        $userType = Get-ObjectPropertyValue -InputObject $user -PropertyName "type"
        if ($environment -ne "AzureCloud") {
            throw "La sesion Azure CLI no coincide con la nube AzureCloud esperada para '$($Row.PackageId)'. Revise az cloud show antes de continuar."
        }
        if ($azureTenant -eq $TenantId.ToString() -and $userType -eq "user" -and $azureAccount -eq $graphAccount) {
            break
        }
        if (-not $azureAuthenticationState.LoginAttempted) {
            Connect-AzureCliForGraph
            continue
        }
        $azureAuthenticationState.Failure = "La cuenta Azure CLI '$azureAccount' o su tenant no coincide con la cuenta Graph '$graphAccount' y el tenant $TenantId despues de autenticar."
        throw $azureAuthenticationState.Failure
    }

    $signedInUser = Invoke-AzureCliJson -Arguments @("ad", "signed-in-user", "show")
    $principalId = [guid]::Empty
    $userId = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $signedInUser -PropertyName "id")
    if (-not [guid]::TryParse($userId, [ref]$principalId)) {
        throw "Azure CLI no devolvio un ID valido del usuario autenticado para comprobar RBAC."
    }

    $roleId = "c883944f-8b7b-4483-af10-35834be79c4a"
    $assignments = @(Get-FoundryRoleAssignments -Scope $scopeInfo.Scope -PrincipalId $principalId)
    foreach ($assignment in $assignments) {
        $definitionId = ConvertTo-CleanString (
            Get-ObjectPropertyValue -InputObject $assignment -PropertyName "roleDefinitionId"
        )
        $assignmentScope = (ConvertTo-CleanString (
            Get-ObjectPropertyValue -InputObject $assignment -PropertyName "scope"
        )).TrimEnd("/")
        $condition = ConvertTo-CleanString (
            Get-ObjectPropertyValue -InputObject $assignment -PropertyName "condition"
        )
        if (
            $definitionId -notmatch "(^|/)$roleId$" -or -not $assignmentScope -or
            ($scopeInfo.Scope -ne $assignmentScope -and
                -not $scopeInfo.Scope.StartsWith("$assignmentScope/", [StringComparison]::OrdinalIgnoreCase)) -or
            $condition
        ) {
            continue
        }

        return "RBAC Foundry Owner verificado por ID $roleId. Usuario: $principalId; ambito objetivo: $($scopeInfo.Scope); ambito asignado: $assignmentScope. No certifica autorizacion efectiva de Graph."
    }

    throw (
        "Foundry '$($Row.PackageId)' requiere Foundry Owner (antes Azure AI Owner; ID $roleId) activo " +
        "en '$($scopeInfo.Scope)' o un ambito padre, directamente o por grupos. " +
        "No se encontro una asignacion verificable sin condiciones. Active PIM si corresponde; " +
        "un rol solo elegible o asignado al agente no es suficiente. No se asignan permisos automaticamente."
    )
}

function Show-ValidateOperationMatrix {
    param(
        [Parameter(Mandatory)][object]$Context,
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][object]$Audit,
        [bool]$PreflightFailed
    )

    $scopes = @(Get-ObjectPropertyValue -InputObject $Context -PropertyName "Scopes")
    $authType = Get-ObjectPropertyValue -InputObject $Context -PropertyName "AuthType"
    $hasWriteScope = "CopilotPackages.ReadWrite.All" -in $scopes
    $hasReadScope = $hasWriteScope -or "CopilotPackages.Read.All" -in $scopes
    $readState = if ($hasReadScope) { "Lectura" } else { "Sin lectura" }
    $writeState = if (-not $hasWriteScope) { "Sin RW" }
        elseif ($authType -ne "Delegated") { "Delegated req" }
        else { "Intentable" }

    $foundryRows = @($Rows | Where-Object { (ConvertTo-CanonicalPlatform $_.Platform) -eq "Foundry" })
    $verifiedIds = @($Audit.Results | Where-Object {
        $_.Phase -eq "PRECHECK" -and $_.Result -eq "RBAC_OK"
    } | Select-Object -ExpandProperty PackageId -Unique)
    $foundryVerifiedCount = @($foundryRows | Where-Object { $_.PackageId -in $verifiedIds }).Count
    $foundryOwnerVerified = $foundryRows.Count -gt 0 -and $foundryVerifiedCount -eq $foundryRows.Count

    $matrix = foreach ($platform in @(
        @{ Label = "Agent Builder"; Platform = "Microsoft 365 Copilot Agent Builder" }
        @{ Label = "Copilot Studio"; Platform = "Copilot Studio" }
        @{ Label = "Foundry"; Platform = "Foundry" }
    )) {
        $validateState = $readState
        $deleteState = if (Test-DeletePlatform $platform.Platform) { $writeState } else { "Omitido" }
        if ($platform.Platform -eq "Foundry") {
            if ($hasReadScope) {
                $validateState = if ($foundryOwnerVerified) { "Lectura + RBAC" } else { "RBAC pendiente" }
            }
            if ($deleteState -eq "Intentable" -and -not $foundryOwnerVerified) {
                $deleteState = "RBAC pendiente"
            }
        }
        [pscustomobject]@{
            Plataforma = $platform.Label
            Validate = $validateState
            Block = $writeState
            Unblock = $(if (Test-UnblockPlatform $platform.Platform) { $writeState } else { "Omitido" })
            Delete = $deleteState
        }
    }

    Write-Host ""
    Write-Host "Operaciones segun sesion validada y politica del script" -ForegroundColor Cyan
    Write-Host "OAuth Graph: lectura=$hasReadScope; escritura=$hasWriteScope; AuthType=$authType."
    Write-Host "RBAC Microsoft 365: no verificado (Get-MgContext no expone esos roles)."
    if ($foundryRows.Count -eq 0) {
        Write-Host "Foundry Owner (Azure): no evaluado; CSV sin Foundry."
    }
    else {
        Write-Host "Foundry Owner (Azure): $foundryVerifiedCount/$($foundryRows.Count) agentes verificados; limitado a los ambitos del CSV."
    }
    $matrix | Format-Table -Wrap -Property @(
        @{ Expression = "Plataforma"; Width = 16 }
        @{ Expression = "Validate"; Width = 14 }
        @{ Expression = "Block"; Width = 13 }
        @{ Expression = "Unblock"; Width = 13 }
        @{ Expression = "Delete"; Width = 14 }
    ) | Out-String -Width 80 | Write-Host
    Write-Host "Sin RW: falta CopilotPackages.ReadWrite.All. Delegated req: requiere sesion Delegated."
    Write-Host "RBAC pendiente: Foundry Owner no verificado para todos los agentes Foundry del CSV."
    Write-Host "Intentable: prerrequisitos detectados; no garantiza autorizacion del servicio."
    Write-Host "Delete sigue siendo experimental; Omitido indica una restriccion del script."
    if ($PreflightFailed) {
        Write-Host "Lote con errores de prevalidacion: no ejecutar cambios." -ForegroundColor Yellow
    }
}

function ConvertTo-PackageId {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    $cleanValue = $Value.Trim()

    # La representación previa del archivo puede mostrar T\_ por
    # escape de Markdown. El valor real esperado por Graph es T_.
    $cleanValue = $cleanValue.Replace("T\_", "T_")

    return $cleanValue
}

function Get-AgentName {
    param(
        [Parameter(Mandatory)]
        [object]$Agent
    )

    foreach ($propertyName in @(
        "displayName",
        "name",
        "title"
    )) {
        $value = ConvertTo-CleanString (
            Get-ObjectPropertyValue `
                -InputObject $Agent `
                -PropertyName $propertyName
        )

        if (-not [string]::IsNullOrWhiteSpace($value)) {
            return $value
        }
    }

    return ""
}

function Get-AgentStatus {
    param(
        [Parameter(Mandatory)]
        [object]$Agent
    )

    $isBlocked = Get-ObjectPropertyValue -InputObject $Agent -PropertyName "isBlocked"

    if ($isBlocked -isnot [bool]) {
        throw "Graph no devolvio un isBlocked booleano verificable."
    }

    if ($isBlocked) {
        return "Blocked"
    }

    return "Unblocked"
}

function Get-HttpStatusCode {
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    if ($ErrorRecord.Exception.Data.Contains("HttpStatus")) {
        return $ErrorRecord.Exception.Data["HttpStatus"]
    }

    $response = Get-ObjectPropertyValue -InputObject $ErrorRecord.Exception -PropertyName "Response"

    if ($null -ne $response) {
        $status = Get-ObjectPropertyValue -InputObject $response -PropertyName "StatusCode"

        if ($null -ne $status) {
            return [int]$status
        }
    }

    return $null
}

function Add-ActionResult {
    param(
        [Parameter(Mandatory)]
        [object]$Audit,

        [Parameter(Mandatory)]
        [string]$PackageId,

        [string]$CsvName,

        [string]$GraphName,

        [string]$PreviousStatus,

        [Parameter(Mandatory)]
        [string]$ActionName,

        [Parameter(Mandatory)]
        [string]$Result,

        [Parameter(Mandatory)]
        [string]$Phase,

        [string]$Message,

        [AllowNull()]
        [object]$HttpStatus,

        [string]$RequestId,

        [string]$ClientRequestId,

        [string]$CurrentStatus,

        [string]$ApiVersion,

        [int]$VerificationAttempt,

        [int]$VerificationRound,

        [int]$Consecutive404
    )

    $entry = [pscustomobject]@{
        TimestampUTC   = (Get-Date).ToUniversalTime().ToString("o")
        RunId          = $Audit.RunId
        TenantId       = $Audit.TenantId
        PackageId      = $PackageId
        CsvName        = $CsvName
        GraphName      = $GraphName
        PreviousStatus = $PreviousStatus
        CurrentStatus  = $CurrentStatus
        Action         = $ActionName
        Phase          = $Phase
        Result         = $Result
        HttpStatus     = $HttpStatus
        RequestId      = $RequestId
        ClientRequestId = $ClientRequestId
        Message        = $Message
    }

    if ($ActionName -eq "Delete") {
        $entry | Add-Member -NotePropertyName ApiVersion -NotePropertyValue $ApiVersion
        $entry | Add-Member -NotePropertyName VerificationAttempt -NotePropertyValue $VerificationAttempt
        $entry | Add-Member -NotePropertyName VerificationRound -NotePropertyValue $VerificationRound
        $entry | Add-Member -NotePropertyName Consecutive404 -NotePropertyValue $Consecutive404
        $entry | Add-Member -NotePropertyName SourceReport -NotePropertyValue $DeleteReportPath
        $entry | Add-Member -NotePropertyName CsvPlatform -NotePropertyValue $Audit.Platforms[$PackageId]
    }

    try {
        $entry |
            Export-Csv `
                -LiteralPath $Audit.ReportPath `
                -Encoding utf8 `
                -Append `
                -WhatIf:$false `
                -Confirm:$false
    }
    catch {
        $exception = [System.IO.IOException]::new(
            "No se pudo persistir el reporte. Se detienen las acciones. Detalle: $($_.Exception.Message)",
            $_.Exception
        )
        $exception.Data["AuditFailure"] = $true
        throw $exception
    }

    $Audit.Results.Add($entry)
}

function Confirm-DeleteIntent {
    param(
        [Parameter(Mandatory)]
        [int]$AgentCount,

        [Parameter(Mandatory)]
        [guid]$ExpectedTenantId
    )

    $requiredWord = "DELETE"

    Write-Host ""
    Write-Warning (
        "DELETE retirara $AgentCount registros de Agent Registry."
    )
    Write-Host (
        "Escriba exactamente: $requiredWord"
    ) -ForegroundColor Yellow

    $enteredWord = Read-Host "Confirmacion para eliminar $AgentCount agentes del tenant $ExpectedTenantId"

    if ($enteredWord -cne $requiredWord) {
        throw "La palabra de confirmacion no coincide. Operacion cancelada."
    }
}

function Assert-GraphPrerequisites {
    $moduleName = "Microsoft.Graph.Authentication"
    $readOnly = $Action -eq "Validate" -or $VerifyDeleteOnly
    $requiredScope = if ($readOnly) {
        "CopilotPackages.Read.All"
    }
    else {
        "CopilotPackages.ReadWrite.All"
    }

    if (-not (Get-Module -ListAvailable -Name $moduleName)) {
        throw (
            "Falta el modulo $moduleName. Instalelo con: " +
            "Install-Module $moduleName -Scope CurrentUser"
        )
    }

    try {
        Import-Module $moduleName -ErrorAction Stop
    }
    catch {
        throw (
            "No se pudo importar el modulo ${moduleName}: " +
            $_.Exception.Message
        )
    }

    foreach ($commandName in @(
        "Get-MgContext",
        "Connect-MgGraph",
        "Invoke-MgGraphRequest",
        "Get-MgRequestContext",
        "Set-MgRequestContext"
    )) {
        if (-not (Get-Command -Name $commandName -Module $moduleName -ErrorAction SilentlyContinue)) {
            throw (
                "El modulo $moduleName no proporciona $commandName. " +
                "Revise o actualice su instalacion antes de continuar."
            )
        }
    }

    $requestCommand = Get-Command -Name Invoke-MgGraphRequest -Module $moduleName

    foreach ($parameterName in @("OutputType", "SkipHttpErrorCheck", "Headers")) {
        if (-not $requestCommand.Parameters.ContainsKey($parameterName)) {
            throw "Actualice $moduleName. Invoke-MgGraphRequest requiere el parametro $parameterName."
        }
    }

    $graphContext = Get-MgContext
    $graphSessionReused = $null -ne $graphContext

    if ($null -eq $graphContext) {
        Write-Host "No hay sesion de Graph. Se solicitara autenticacion automaticamente para $Action en el tenant $TenantId con $requiredScope."
        Write-Host "El SDK puede reutilizar credenciales guardadas; solicitara interaccion solo cuando sea necesario."

        Connect-MgGraph `
            -TenantId $TenantId.ToString() `
            -Environment Global `
            -Scopes $requiredScope `
            -ContextScope CurrentUser `
            -NoWelcome

        $graphContext = Get-MgContext
    }

    if ($null -eq $graphContext) {
        throw "No se pudo establecer una sesion con Microsoft Graph."
    }

    $contextTenantId = ConvertTo-CleanString (
        Get-ObjectPropertyValue -InputObject $graphContext -PropertyName "TenantId"
    )

    $parsedTenantId = [guid]::Empty

    if (
        -not [guid]::TryParse($contextTenantId, [ref]$parsedTenantId) -or
        $parsedTenantId -ne $TenantId
    ) {
        throw (
            "Tenant incorrecto. Esperado: $TenantId. Sesion: '$contextTenantId'. " +
            "Conectese explicitamente al tenant esperado antes de continuar."
        )
    }

    $environment = ConvertTo-CleanString (
        Get-ObjectPropertyValue -InputObject $graphContext -PropertyName "Environment"
    )

    if ($environment -ne "Global") {
        throw (
            "La sesion usa el entorno '$environment', pero este script " +
            "utiliza graph.microsoft.com (Global). Conectese al entorno Global."
        )
    }

    $scopes = @(
        Get-ObjectPropertyValue -InputObject $graphContext -PropertyName "Scopes"
    )

    if (
        $requiredScope -notin $scopes -and
        -not ($readOnly -and "CopilotPackages.ReadWrite.All" -in $scopes)
    ) {
        throw (
            "La sesion de Microsoft Graph no contiene el permiso $requiredScope. " +
            "Autentiquese con ese permiso y el consentimiento correspondiente " +
            "en el tenant correcto antes de continuar."
        )
    }

    $authType = ConvertTo-CleanString (
        Get-ObjectPropertyValue -InputObject $graphContext -PropertyName "AuthType"
    )

    if (-not $readOnly -and $authType -ne "Delegated") {
        throw "Las acciones de escritura de este script requieren una sesion Delegated."
    }

    if ($graphSessionReused) {
        Write-Host "Sesion de Graph existente validada: se reutiliza sin forzar autenticacion interactiva."
    }

    Write-Host "Prerrequisitos validados. Tenant: $TenantId" -ForegroundColor Green

    return $graphContext
}

function Invoke-PackageRequest {
    param(
        [Parameter(Mandatory)]
        [ValidateSet("GET", "POST", "DELETE")]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Uri,

        [switch]$AllowNotFound
    )

    $absoluteUri = $null

    if (
        -not [uri]::TryCreate($Uri, [System.UriKind]::Absolute, [ref]$absoluteUri) -or
        $absoluteUri.Scheme -ne "https" -or
        $absoluteUri.Host -ne "graph.microsoft.com" -or
        $absoluteUri.Port -ne 443 -or
        $absoluteUri.UserInfo -or
        $absoluteUri.Fragment -or
        $absoluteUri.AbsolutePath -notmatch "^/(v1\.0|beta)/copilot/admin/catalog/packages/"
    ) {
        throw "URI de paquete no permitida: '$Uri'. Se requiere HTTPS y el catalogo de graph.microsoft.com."
    }

    # Las URI absolutas alteran el entorno interno en algunas versiones del SDK.
    $sdkUri = [uri]::new($absoluteUri.PathAndQuery, [System.UriKind]::Relative)

    if ($null -ne $graphAuthenticationState.Failure) {
        $authenticationError = [System.InvalidOperationException]::new(
            "Solicitud omitida: la autenticacion de Graph ya fallo en esta ejecucion. " +
            "No se volvera a solicitar inicio de sesion por cada agente. " +
            $graphAuthenticationState.Failure.Message
        )
        $authenticationError.Data["AuthenticationFailure"] = $true
        throw $authenticationError
    }

    $liveContext = Get-MgContext

    if ($null -eq $liveContext) {
        throw "La sesion de Graph dejo de estar disponible. No se envio la solicitud."
    }

    $liveTenantId = ConvertTo-CleanString (
        Get-ObjectPropertyValue -InputObject $liveContext -PropertyName "TenantId"
    )
    $liveEnvironment = ConvertTo-CleanString (
        Get-ObjectPropertyValue -InputObject $liveContext -PropertyName "Environment"
    )

    if ($liveTenantId -ne $TenantId.ToString() -or $liveEnvironment -ne "Global") {
        throw "La sesion de Graph cambio de tenant o entorno. No se envio la solicitud."
    }

    $attempt = 0

    while ($true) {
        $clientRequestId = [guid]::NewGuid().ToString()
        $requestId = ""
        $httpStatus = $null
        $response = $null

        try {
            $response = Invoke-MgGraphRequest `
                -Method $Method `
                -Uri $sdkUri `
                -Headers @{
                    "client-request-id" = $clientRequestId
                    "return-client-request-id" = "true"
                } `
                -OutputType HttpResponseMessage `
                -SkipHttpErrorCheck `
                -ErrorAction Stop

            $httpStatus = [int]$response.StatusCode
            $headerValues = $null

            if ($response.Headers.TryGetValues("request-id", [ref]$headerValues)) {
                $requestId = @($headerValues)[0]
            }

            if ($response.IsSuccessStatusCode -or ($AllowNotFound -and $httpStatus -eq 404)) {
                $body = if ($null -ne $response.Content) {
                    $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                }
                else {
                    ""
                }

                return [pscustomobject]@{
                    HttpStatus = $httpStatus
                    RequestId = $requestId
                    ClientRequestId = $clientRequestId
                    Body = $body
                }
            }

            $delay = [math]::Pow(2, $attempt + 1)
            $retryAfter = $response.Headers.RetryAfter

            if ($null -ne $retryAfter) {
                if ($null -ne $retryAfter.Delta) {
                    $delay = [math]::Max($delay, $retryAfter.Delta.TotalSeconds)
                }
                elseif ($null -ne $retryAfter.Date) {
                    $delay = [math]::Max($delay, ($retryAfter.Date - [DateTimeOffset]::UtcNow).TotalSeconds)
                }
            }

            if (
                $Method -eq "GET" -and
                $httpStatus -in @(429, 500, 502, 503, 504) -and
                $attempt -lt 3 -and
                $delay -le 30
            ) {
                Write-Warning "Lectura HTTP $httpStatus. Reintento en $([math]::Ceiling($delay)) segundo(s). RequestId: $requestId"
                $response.Dispose()
                $response = $null
                Start-Sleep -Seconds ([math]::Ceiling($delay))
                $attempt++
                continue
            }

            throw "Graph devolvio HTTP $httpStatus ($($response.ReasonPhrase)). RequestId: $requestId"
        }
        catch {
            $exception = $_.Exception
            $innerException = $exception
            $authenticationFailed = $httpStatus -eq 401
            $invalidSdkUri = $false
            while ($null -ne $innerException) {
                if (
                    $innerException.GetType().FullName -in @(
                        "Azure.Identity.AuthenticationFailedException",
                        "Azure.Identity.CredentialUnavailableException",
                        "Microsoft.Identity.Client.MsalUiRequiredException",
                        "Microsoft.Identity.Client.MsalClientException"
                    ) -or
                    $innerException.Message -match '\b(InteractiveBrowserCredential|DeviceCodeCredential|BrokerCredential)\s+authentication failed\b'
                ) {
                    $authenticationFailed = $true
                }
                if ($innerException -is [System.UriFormatException]) {
                    $invalidSdkUri = $true
                }
                $innerException = $innerException.InnerException
            }

            if ($authenticationFailed) {
                $exception = [System.InvalidOperationException]::new(
                    "La autenticacion de Microsoft Graph fallo o fue cancelada. " +
                    "Se suspenden las solicitudes a Graph durante el resto de esta ejecucion para evitar autenticaciones repetidas. " +
                    "Restablezca la sesion explicitamente con Disconnect-MgGraph y Connect-MgGraph para el tenant '$TenantId' " +
                    "y el permiso de la accion. Si falla el navegador, utilice -UseDeviceCode. " +
                    "Si ya hubo escrituras, revise el reporte y compruebe su estado antes de repetirlas. " +
                    "Detalle: $($exception.Message)",
                    $exception
                )
                $exception.Data["AuthenticationFailure"] = $true
                $graphAuthenticationState.Failure = $exception
            }
            elseif ($invalidSdkUri) {
                $exception = [System.InvalidOperationException]::new(
                    "El SDK no pudo preparar la solicitud a '$absoluteUri'. " +
                    "La URI fue validada. Restablezca la sesion con Disconnect-MgGraph y " +
                    "Connect-MgGraph -TenantId '$TenantId' -Environment Global con el permiso correspondiente. " +
                    "No reejecute escrituras de resultado incierto sin comprobar su estado. " +
                    "Detalle: $($exception.Message)",
                    $exception
                )
            }

            $exception.Data["HttpStatus"] = $httpStatus
            $exception.Data["RequestId"] = $requestId
            $exception.Data["ClientRequestId"] = $clientRequestId
            throw $exception
        }
        finally {
            if ($null -ne $response) {
                $response.Dispose()
            }
        }
    }
}

function Assert-PackageIdentity {
    param(
        [Parameter(Mandatory)]
        [object]$Agent,

        [Parameter(Mandatory)]
        [object]$Row
    )

    $graphId = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $Agent -PropertyName "id")
    $graphName = Get-AgentName -Agent $Agent

    if ($graphId -cne $Row.PackageId) {
        throw "Graph devolvio un id diferente o ausente. Esperado: '$($Row.PackageId)'. Recibido: '$graphId'."
    }

    if ([string]::IsNullOrWhiteSpace($graphName)) {
        throw "Graph no devolvio un nombre verificable para '$($Row.PackageId)'."
    }

    if (-not $SkipNameValidation -and $Row.Name -cne $graphName) {
        throw "El nombre del CSV '$($Row.Name)' no coincide con Graph '$graphName'."
    }

    $graphType = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $Agent -PropertyName "type")
    $graphPlatform = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $Agent -PropertyName "platform")

    if ([string]::IsNullOrWhiteSpace($graphType)) {
        throw "Graph no devolvio un type verificable para '$($Row.PackageId)'."
    }

    if ([string]::IsNullOrWhiteSpace($graphPlatform)) {
        throw "Graph no devolvio una plataforma verificable para '$($Row.PackageId)'."
    }

    if (
        $Row.Platform -and
        (ConvertTo-CanonicalPlatform $graphPlatform) -ne (ConvertTo-CanonicalPlatform $Row.Platform)
    ) {
        throw "La plataforma de Graph '$graphPlatform' no coincide con el CSV '$($Row.Platform)'."
    }

    if ($Row.Publisher) {
        $graphPublisher = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $Agent -PropertyName "publisher")

        if ($graphPublisher -cne $Row.Publisher) {
            throw "El publicador de Graph '$graphPublisher' no coincide con el CSV '$($Row.Publisher)'."
        }
    }

    $identityWarning = ""

    if ($Row.EntraAgentId) {
        $graphEntraId = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $Agent -PropertyName "agentIdentityId")

        if ([string]::IsNullOrWhiteSpace($graphEntraId)) {
            $identityWarning = (
                "Graph no devolvio agentIdentityId para '$($Row.PackageId)'. " +
                "No se pudo corroborar la identidad Entra del CSV. " +
                "Se continua con los demas controles de identidad del paquete."
            )
        }
        elseif ($graphEntraId -ne $Row.EntraAgentId) {
            throw (
                "La identidad Entra de Graph no coincide con el CSV. " +
                "CSV='$($Row.EntraAgentId)'; Graph='$graphEntraId'."
            )
        }
    }

    $null = Get-AgentStatus -Agent $Agent

    return $identityWarning
}

function Get-RequestDiagnostics {
    param(
        [object]$Response,

        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    if ($null -ne $ErrorRecord) {
        return @{
            HttpStatus = Get-HttpStatusCode -ErrorRecord $ErrorRecord
            RequestId = [string]$ErrorRecord.Exception.Data["RequestId"]
            ClientRequestId = [string]$ErrorRecord.Exception.Data["ClientRequestId"]
        }
    }

    return @{
        HttpStatus = $Response.HttpStatus
        RequestId = $Response.RequestId
        ClientRequestId = $Response.ClientRequestId
    }
}

function Wait-PackageState {
    param(
        [Parameter(Mandatory)]
        [object]$Row,

        [Parameter(Mandatory)]
        [string]$ReadUri
    )

    $diagnostics = @{}
    $currentStatus = ""
    $message = "El paquete no alcanzo el estado esperado en las consultas de verificacion."
    $maxPolls = 5
    $pollIntervalSeconds = 2

    for ($poll = 1; $poll -le $maxPolls; $poll++) {
        try {
            $response = Invoke-PackageRequest -Method GET -Uri $ReadUri
            $diagnostics = Get-RequestDiagnostics -Response $response

            $agent = $response.Body | ConvertFrom-Json
            $identityWarning = Assert-PackageIdentity -Agent $agent -Row $Row
            $currentStatus = Get-AgentStatus -Agent $agent

            if (
                ($Action -eq "Block" -and $currentStatus -eq "Blocked") -or
                ($Action -eq "Unblock" -and $currentStatus -eq "Unblocked")
            ) {
                return [pscustomobject]@{
                    Confirmed = $true
                    CurrentStatus = $currentStatus
                    Diagnostics = $diagnostics
                    Message = ("Estado verificado mediante una consulta posterior. $identityWarning").Trim()
                }
            }
        }
        catch {
            if ($_.Exception.Data.Contains("HttpStatus")) {
                $diagnostics = Get-RequestDiagnostics -ErrorRecord $_
            }

            $message = "No se pudo verificar el estado: $($_.Exception.Message)"
            Write-Warning $message
            break
        }

        if ($poll -lt $maxPolls) {
            Write-Host "Verificacion de $Action para 1 agente [$($Row.PackageId)]: consulta $poll de $maxPolls sin confirmar. Nueva lectura en $pollIntervalSeconds segundos; no se repite la escritura."
            Start-Sleep -Seconds $pollIntervalSeconds
        }
    }

    return [pscustomobject]@{
        Confirmed = $false
        CurrentStatus = $currentStatus
        Diagnostics = $diagnostics
        Message = $message
    }
}

function Wait-PackageDeletion {
    param(
        [Parameter(Mandatory)]
        [object[]]$Items,

        [Parameter(Mandatory)]
        [object]$Audit
    )

    $pending = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Items) {
        $pending.Add([pscustomobject]@{
            Item = $item
            Diagnostics = @{}
            CurrentStatus = ""
            Attempts = 0
            Consecutive404 = 0
            Discrepancy = $false
        })
    }

    $startedAt = Get-Date
    $deadline = $startedAt.AddSeconds(300)
    $confirmedCount = 0
    $failedCount = 0
    $attempts = 0
    $round = 0
    $updateProgress = {
        $elapsed = [math]::Max(0, [int]((Get-Date) - $startedAt).TotalSeconds)
        $status = "Tiempo: ${elapsed}/300 s | Ronda: $round | Intentos GET: $attempts | Confirmados: $confirmedCount/$($Items.Count) agentes | Pendientes: $($pending.Count) | Sin confirmar: $failedCount"
        Write-Progress -Id 365 -Activity "Verificando eliminacion de $($Items.Count) agentes" `
            -Status $status -PercentComplete ([math]::Min(100, $elapsed / 3)) `
            -SecondsRemaining ([math]::Max(0, 300 - $elapsed))
    }

    Write-Host "Verificacion conjunta de $($Items.Count) agentes durante un maximo de 5 minutos, sin repetir DELETE. Se requieren 3 rondas consecutivas con HTTP 404 en v1.0 y beta."
    try {
        & $updateProgress
        while ($pending.Count -gt 0 -and (Get-Date) -lt $deadline) {
            $round++
            foreach ($entry in @($pending.ToArray())) {
                if ((Get-Date) -ge $deadline) {
                    break
                }

                $item = $entry.Item
                $observations = @{}
                $verificationError = ""
                foreach ($apiVersion in @("v1.0", "beta")) {
                    if ((Get-Date) -ge $deadline) {
                        break
                    }
                    $attempts++
                    $entry.Attempts++
                    $diagnostics = @{}
                    & $updateProgress
                    try {
                        $uri = "https://graph.microsoft.com/$apiVersion/copilot/admin/catalog/packages/$([uri]::EscapeDataString($item.Row.PackageId))"
                        $response = Invoke-PackageRequest -Method GET -Uri $uri -AllowNotFound
                        $diagnostics = Get-RequestDiagnostics -Response $response
                        $observations[$apiVersion] = $response.HttpStatus
                        if ($response.HttpStatus -eq 404) {
                            $observationResult = "OBSERVED_ABSENT"
                            $observationMessage = "HTTP 404 observado; aun requiere corroboracion en ambas versiones durante 3 rondas consecutivas."
                        }
                        else {
                            $observationResult = "OBSERVED_PRESENT"
                            $observationMessage = "El catalogo aun devuelve el paquete."
                            $agent = $response.Body | ConvertFrom-Json
                            $null = Assert-PackageIdentity -Agent $agent -Row $item.Row
                            $entry.CurrentStatus = Get-AgentStatus -Agent $agent
                        }
                    }
                    catch {
                        if ($_.Exception.Data.Contains("HttpStatus") -or $diagnostics.Count -eq 0) {
                            $diagnostics = Get-RequestDiagnostics -ErrorRecord $_
                        }
                        $verificationError = "No se pudo verificar la eliminacion en ${apiVersion}: $($_.Exception.Message)"
                        $observationResult = "VERIFICATION_ERROR"
                        $observationMessage = $verificationError
                    }

                    $entry.Diagnostics = $diagnostics
                    if ($observationResult -ne "OBSERVED_ABSENT") {
                        $entry.Consecutive404 = 0
                    }
                    Add-ActionResult -Audit $Audit -PackageId $item.Row.PackageId -CsvName $item.Row.Name `
                        -GraphName $item.GraphName -ActionName "Delete" -Phase "VERIFY" `
                        -Result $observationResult -ApiVersion $apiVersion -VerificationAttempt $entry.Attempts `
                        -VerificationRound $round -Consecutive404 $entry.Consecutive404 `
                        @diagnostics -Message $observationMessage
                    if ($verificationError) {
                        break
                    }
                }

                $completeRound = $observations.Count -eq 2
                $bothAbsent = $completeRound -and $observations["v1.0"] -eq 404 -and $observations["beta"] -eq 404
                if ($bothAbsent -and -not $verificationError) {
                    $entry.Consecutive404++
                    $entry.Discrepancy = $false
                    $entry.CurrentStatus = "AbsencePending"
                }
                else {
                    $entry.Consecutive404 = 0
                    $entry.Discrepancy = $completeRound -and $observations["v1.0"] -ne $observations["beta"]
                    if ($entry.Discrepancy) {
                        $entry.CurrentStatus = "ApiDiscrepancy"
                        Add-ActionResult -Audit $Audit -PackageId $item.Row.PackageId -CsvName $item.Row.Name `
                            -GraphName $item.GraphName -ActionName "Delete" -Phase "VERIFY" -Result "API_DISCREPANCY" `
                            -VerificationRound $round -VerificationAttempt $entry.Attempts `
                            -CurrentStatus "ApiDiscrepancy" `
                            -Message "Discrepancia: v1.0=$($observations['v1.0']); beta=$($observations['beta']). No confirma ausencia."
                    }
                }

                $confirmed = $entry.Consecutive404 -ge 3
                if ($confirmed -or $verificationError) {
                    $diagnostics = $entry.Diagnostics
                    $result = if ($confirmed) { "CONFIRMED" } else { "UNCONFIRMED" }
                    $message = if ($confirmed) {
                        $entry.CurrentStatus = "AbsentFromCatalog"
                        "Ausencia corroborada: 3 rondas consecutivas con HTTP 404 en v1.0 y beta. No demuestra purga ni eliminacion de la identidad Entra."
                    }
                    else {
                        $verificationError
                    }
                    Add-ActionResult -Audit $Audit -PackageId $item.Row.PackageId -CsvName $item.Row.Name `
                        -GraphName $item.GraphName -PreviousStatus $item.GraphStatus -ActionName "Delete" `
                        -Phase "VERIFY" -Result $result -CurrentStatus $entry.CurrentStatus `
                        -VerificationRound $round -VerificationAttempt $entry.Attempts `
                        -Consecutive404 $entry.Consecutive404 @diagnostics -Message $message
                    if ($confirmed) {
                        $confirmedCount++
                    }
                    else {
                        $failedCount++
                        Write-Warning "Eliminacion sin confirmar para 1 agente '$($item.Row.PackageId)': $message"
                    }
                    $null = $pending.Remove($entry)
                }
                & $updateProgress
            }

            for ($second = 0; $second -lt 5 -and $pending.Count -gt 0 -and (Get-Date) -lt $deadline; $second++) {
                Start-Sleep -Seconds 1
                & $updateProgress
            }
        }

        foreach ($entry in $pending) {
            $item = $entry.Item
            $diagnostics = $entry.Diagnostics
            $message = "Eliminacion sin confirmar al alcanzar el limite de 5 minutos. Intentos: $($entry.Attempts); rondas consecutivas con ausencia en ambas versiones: $($entry.Consecutive404)/3; discrepancia actual: $($entry.Discrepancy). Consulte el estado posteriormente sin repetir DELETE."
            Add-ActionResult -Audit $Audit -PackageId $item.Row.PackageId -CsvName $item.Row.Name `
                -GraphName $item.GraphName -PreviousStatus $item.GraphStatus -ActionName "Delete" `
                -Phase "VERIFY" -Result "UNCONFIRMED" -CurrentStatus $entry.CurrentStatus `
                -VerificationRound $round -VerificationAttempt $entry.Attempts `
                -Consecutive404 $entry.Consecutive404 @diagnostics -Message $message
            Write-Warning "Eliminacion sin confirmar para 1 agente '$($item.Row.PackageId)': $message"
        }

        Write-Host "Verificacion finalizada: $confirmedCount agentes con ausencia corroborada; $($pending.Count) agentes pendientes; $failedCount agentes con errores de verificacion; $attempts intentos GET; $([int]((Get-Date) - $startedAt).TotalSeconds) segundos."
        return ($confirmedCount -eq $Items.Count)
    }
    finally {
        Write-Progress -Id 365 -Activity "Verificando eliminacion de $($Items.Count) agentes" -Completed
    }
}

if ($VerifyDeleteOnly -and ($Action -ne "Delete" -or $WhatIfPreference)) {
    throw "VerifyDeleteOnly requiere -Action Delete y no admite -WhatIf; siempre es de solo lectura."
}

if ($VerifyDeleteOnly) {
    $DeleteReportPath = (Resolve-Path -LiteralPath $DeleteReportPath).Path
    $sourceEvents = @(Import-Csv -LiteralPath $DeleteReportPath)
    if ($sourceEvents.Count -eq 0) {
        throw "El reporte anterior no contiene registros."
    }
    foreach ($column in @("RunId", "TenantId", "PackageId", "CsvName", "Action", "Phase", "Result")) {
        if ($column -notin $sourceEvents[0].PSObject.Properties.Name) {
            throw "El reporte anterior no contiene la columna requerida: '$column'."
        }
    }
    $sourceRunIds = @($sourceEvents.RunId | Select-Object -Unique)
    if ($sourceRunIds.Count -ne 1 -or [string]::IsNullOrWhiteSpace($sourceRunIds[0])) {
        throw "El reporte anterior debe contener un unico RunId no vacio."
    }
    foreach ($event in $sourceEvents) {
        $sourceTenant = [guid]::Empty
        if (
            -not [guid]::TryParse($event.TenantId, [ref]$sourceTenant) -or $sourceTenant -ne $TenantId -or
            $event.Action -ne "Delete" -or $event.PackageId -notmatch "^T_[A-Za-z0-9-]+$"
        ) {
            throw "El reporte anterior debe corresponder al tenant esperado, a Delete y a PackageId validos."
        }
    }
    $normalizedRows = @(
        foreach ($group in ($sourceEvents | Group-Object PackageId)) {
            $evidence = @($group.Group | Where-Object {
                $_.Result -in @("INTENT", "ACCEPTED", "REQUEST_UNCERTAIN") -or $_.Phase -eq "VERIFY"
            })
            if ($evidence.Count -eq 0) {
                continue
            }
            $names = @($group.Group.CsvName | Select-Object -Unique)
            if ($names.Count -ne 1 -or [string]::IsNullOrWhiteSpace($names[0])) {
                throw "El reporte anterior contiene nombres ausentes o contradictorios para '$($group.Name)'."
            }
            $sourcePlatforms = @(
                $group.Group |
                    ForEach-Object {
                        ConvertTo-CanonicalPlatform (ConvertTo-CleanString (
                            Get-ObjectPropertyValue -InputObject $_ -PropertyName "CsvPlatform"
                        ))
                    } |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                    Sort-Object -Unique
            )
            if ($sourcePlatforms.Count -gt 1) {
                throw "El reporte anterior contiene plataformas contradictorias para '$($group.Name)'."
            }
            [pscustomobject]@{
                PackageId = $group.Name
                Name = $names[0]
                CsvStatus = ""
                Publisher = ""
                PublisherType = ""
                Platform = $(if ($sourcePlatforms.Count -eq 1) { $sourcePlatforms[0] } else { "" })
                EntraAgentId = ""
            }
        }
    )
    if ($normalizedRows.Count -eq 0) {
        throw "El reporte anterior no contiene agentes con intentos de eliminacion o verificacion previa."
    }
}
else {
$resolvedCsvPath = (
    Resolve-Path -LiteralPath $CsvPath
).Path

$rows = @(
    Import-Csv -LiteralPath $resolvedCsvPath
)

if ($rows.Count -eq 0) {
    throw "El archivo CSV no contiene registros."
}

$headers = @(
    $rows[0].PSObject.Properties.Name
)

foreach ($requiredColumn in @(
    $IdColumn,
    $NameColumn,
    "Status",
    "Publisher",
    "Publisher Type",
    "Platform",
    "Entra agent ID"
)) {
    if ($requiredColumn -notin $headers) {
        throw (
            "El CSV no contiene la columna requerida: " +
            "'$requiredColumn'."
        )
    }
}

$normalizedRows = foreach ($row in $rows) {
    $rawPackageId = ConvertTo-CleanString (
        Get-ObjectPropertyValue `
            -InputObject $row `
            -PropertyName $IdColumn
    )

    $packageId = ConvertTo-PackageId -Value $rawPackageId

    [pscustomobject]@{
        PackageId = $packageId
        Name = ConvertTo-CleanString (
            Get-ObjectPropertyValue `
                -InputObject $row `
                -PropertyName $NameColumn
        )
        CsvStatus = ConvertTo-CleanString (
            Get-ObjectPropertyValue `
                -InputObject $row `
                -PropertyName "Status"
        )
        Publisher = ConvertTo-CleanString (
            Get-ObjectPropertyValue `
                -InputObject $row `
                -PropertyName "Publisher"
        )
        PublisherType = ConvertTo-CleanString (
            Get-ObjectPropertyValue `
                -InputObject $row `
                -PropertyName "Publisher Type"
        )
        Platform = ConvertTo-CleanString (
            Get-ObjectPropertyValue `
                -InputObject $row `
                -PropertyName "Platform"
        )
        EntraAgentId = ConvertTo-CleanString (
            Get-ObjectPropertyValue `
                -InputObject $row `
                -PropertyName "Entra agent ID"
        )
        FoundryResourceId = ConvertTo-CleanString (
            Get-ObjectPropertyValue -InputObject $row -PropertyName "Foundry resource Id"
        )
    }
}

$missingIds = @(
    $normalizedRows |
        Where-Object {
            [string]::IsNullOrWhiteSpace($_.PackageId)
        }
)

if ($missingIds.Count -gt 0) {
    throw (
        "$($missingIds.Count) registros no tienen Title ID."
    )
}

$invalidIds = @(
    $normalizedRows |
        Where-Object {
            $_.PackageId -notmatch "^T_[A-Za-z0-9-]+$"
        }
)

if ($invalidIds.Count -gt 0) {
    $invalidList = (
        $invalidIds.PackageId -join ", "
    )

    throw (
        "Se encontraron Title ID con formato inesperado: " +
        $invalidList
    )
}

$duplicates = @(
    $normalizedRows |
        Group-Object PackageId |
        Where-Object Count -gt 1
)

if ($duplicates.Count -gt 0) {
    throw (
        "El CSV contiene Title ID duplicados: " +
        ($duplicates.Name -join ", ")
    )
}

$missingPlatforms = @(
    $normalizedRows |
        Where-Object {
            [string]::IsNullOrWhiteSpace($_.Platform)
        }
)

if ($missingPlatforms.Count -gt 0) {
    throw (
        "El CSV contiene agentes con Platform vacia. Revise el export antes de continuar."
    )
}

$emptyNames = @($normalizedRows | Where-Object { [string]::IsNullOrWhiteSpace($_.Name) })

if ($emptyNames.Count -gt 0) {
    throw "El CSV contiene nombres vacios. Revise el export antes de continuar."
}
}

if ($Action -ne "Validate" -and -not $VerifyDeleteOnly -and $WriteApiVersion -ne "beta") {
    throw "Las acciones de escritura de este script requieren -WriteApiVersion beta."
}

if ($Action -eq "Delete" -and -not $VerifyDeleteOnly -and -not $ConfirmDelete) {
    throw "DELETE requiere -ConfirmDelete, incluso con -WhatIf."
}

$requiresFoundryRbac = -not $VerifyDeleteOnly -and $Action -in @("Validate", "Delete")
if ($requiresFoundryRbac) {
    foreach ($row in $normalizedRows) {
        if ((ConvertTo-CanonicalPlatform $row.Platform) -eq "Foundry") {
            $null = Get-FoundryRbacScope -Row $row
        }
    }
}

Write-Host ""
$agentCount = $normalizedRows.Count
$operationMode = if ($WhatIfPreference) {
    "Simulacion"
}
elseif ($Action -eq "Validate" -or $VerifyDeleteOnly) {
    "Validacion de solo lectura"
}
else {
    "Aplicacion de cambios"
}
$inputSource = if ($VerifyDeleteOnly) { "reporte anterior" } else { "CSV" }
Write-Host "Input validado localmente: leidos $agentCount agentes del $inputSource. Modo: $operationMode." -ForegroundColor Green

$precheckRows = @($normalizedRows)
if (-not $VerifyDeleteOnly) {
    $agentsOutsideDeleteScope = @($normalizedRows | Where-Object {
        -not (Test-DeletePlatform $_.Platform)
    })
    if ($agentsOutsideDeleteScope.Count -gt 0) {
        $platformsOutsideDeleteScope = ($agentsOutsideDeleteScope.Platform | Sort-Object -Unique) -join ", "
        Write-Warning (
            "Eliminacion fuera del alcance de soporte del script: $($agentsOutsideDeleteScope.Count) de $agentCount agentes del CSV ($platformsOutsideDeleteScope). " +
            "Solo se contemplan Copilot Studio, Agent Builder y Foundry para eliminacion. " +
            "No se garantiza que los agentes de otras plataformas puedan eliminarse con esta API; no es una restriccion de Graph confirmada. " +
            "Validate y Block no se bloquean por esta advertencia. Delete omite estas plataformas, incluso con -WhatIf. Unblock omite Foundry."
        )
    }
    if ($Action -eq "Delete") {
        $precheckRows = @($normalizedRows | Where-Object { Test-DeletePlatform $_.Platform })
        Write-Host "Delete: $($precheckRows.Count) agentes elegibles; $($agentsOutsideDeleteScope.Count) agentes omitidos por plataforma."
    }
    elseif ($Action -eq "Unblock") {
        $precheckRows = @($normalizedRows | Where-Object { Test-UnblockPlatform $_.Platform })
        $unblockSkippedCount = $agentCount - $precheckRows.Count
        if ($unblockSkippedCount -gt 0) {
            Write-Warning "Unblock omite $unblockSkippedCount agentes Foundry: se observaron desbloqueos transitorios que volvieron a Blocked. Gestione estos agentes desde el portal y compruebe que el estado se mantenga. No se enviaran solicitudes para ellos."
            Write-Host "Unblock: $($precheckRows.Count) agentes elegibles; $unblockSkippedCount agentes omitidos por plataforma."
        }
    }
}

$normalizedRows |
    Format-Table -Wrap -Property @(
        @{ Label = "Agente"; Expression = { $_.Name }; Width = 28 }
        @{ Label = "ID"; Expression = { $_.PackageId }; Width = 38 }
    ) | Out-String -Width 80 | Write-Host

$context = Assert-GraphPrerequisites

Write-Host ""
Write-Host "Cuenta: $($context.Account)"
Write-Host "Tenant: $($context.TenantId)"
Write-Host "Accion: $Action; agentes involucrados: $agentCount; modo: $operationMode"
Write-Host "Read API: $ReadApiVersion"
Write-Host "Write API: $WriteApiVersion"
Write-Host ""

$reportProvider = $null
$reportDrive = $null
$resolvedReportFolder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    $ReportFolder,
    [ref]$reportProvider,
    [ref]$reportDrive
)

if ($reportProvider.Name -ne "FileSystem") {
    throw "ReportFolder debe ser una carpeta del sistema de archivos."
}

try {
    $reportDirectory = [System.IO.Directory]::CreateDirectory($resolvedReportFolder)
}
catch {
    throw (
        "No se pudo preparar la carpeta de reportes '$resolvedReportFolder'. " +
        "Verifique los permisos y que la ruta no corresponda a un archivo. " +
        "Detalle: " + $_.Exception.Message
    )
}

$runId = [guid]::NewGuid().ToString()
$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$reportPath = Join-Path $reportDirectory.FullName "Agent365-$Action-$timestamp-$runId.csv"
$reportStream = [System.IO.File]::Open($reportPath, [System.IO.FileMode]::CreateNew)
$reportStream.Dispose()
$audit = [pscustomobject]@{
    RunId = $runId
    TenantId = $TenantId.ToString()
    ReportPath = $reportPath
    Results = [System.Collections.Generic.List[object]]::new()
    Platforms = @{}
}

foreach ($row in $normalizedRows) {
    $audit.Platforms[$row.PackageId] = $row.Platform
    $planMessage = if ($VerifyDeleteOnly) {
        "Pendiente de corroborar ausencia del catalogo desde el reporte anterior. No se enviaran escrituras."
    }
    else {
        "Pendiente de prevalidacion."
    }
    Add-ActionResult -Audit $audit -PackageId $row.PackageId -CsvName $row.Name `
        -ActionName $Action -Phase "PLAN" -Result "PLANNED" -Message $planMessage
    $skipMessage = ""
    if (-not $VerifyDeleteOnly) {
        if ($Action -eq "Delete" -and -not (Test-DeletePlatform $row.Platform)) {
            $skipMessage = "Agente omitido: plataforma '$($row.Platform)' fuera del alcance de Delete. Solo se admiten Copilot Studio, Agent Builder y Foundry. No se consultara ni modificara este paquete."
        }
        elseif ($Action -eq "Unblock" -and -not (Test-UnblockPlatform $row.Platform)) {
            $skipMessage = "Agente omitido: Unblock de '$($row.Platform)' deshabilitado en este script por desbloqueos Foundry transitorios. Gestione el desbloqueo desde el portal y compruebe su persistencia. No se consultara ni modificara este paquete."
        }
    }
    if ($skipMessage) {
        Add-ActionResult -Audit $audit -PackageId $row.PackageId -CsvName $row.Name `
            -ActionName $Action -Phase "PLAN" -Result "SKIPPED_PLATFORM" -Message $skipMessage
    }
}

$plan = [System.Collections.Generic.List[object]]::new()
$preflightFailed = $false
$requestContext = Get-MgRequestContext
$previousRetry = $requestContext.MaxRetry
$previousTimeout = [int]$requestContext.ClientTimeout.TotalSeconds
$requestSettingsChanged = (
    ($VerifyDeleteOnly -or $precheckRows.Count -gt 0) -and
    ($previousRetry -ne 0 -or $previousTimeout -ne 60)
)

try {
    if ($requestSettingsChanged) {
        Set-MgRequestContext -MaxRetry 0 -ClientTimeout 60 -WhatIf:$false -Confirm:$false | Out-Null
    }
    if ($VerifyDeleteOnly) {
        $missingPlatformCount = @($normalizedRows | Where-Object { [string]::IsNullOrWhiteSpace($_.Platform) }).Count
        if ($missingPlatformCount -gt 0) {
            Write-Warning "Para $missingPlatformCount de $agentCount agentes del reporte anterior, la plataforma original no esta disponible: no se comparara con el CSV. Graph debe informar una plataforma no vacia si el paquete aun existe; se mantienen los demas controles."
        }
        foreach ($row in $normalizedRows) {
            $plan.Add([pscustomobject]@{
                Row = $row
                GraphName = $row.Name
                GraphStatus = ""
            })
        }
        if (-not (Wait-PackageDeletion -Items $plan.ToArray() -Audit $audit)) {
            throw "La verificacion de $agentCount agentes termino con estados sin confirmar. No se envio ningun DELETE. Revise $reportPath."
        }
        return
    }

    $precheckIndex = 0
    foreach ($row in $precheckRows) {
        $precheckIndex++
        Write-Host "Prevalidacion: leyendo agente $precheckIndex de $($precheckRows.Count) en Graph [$($row.PackageId)]. Modo: $operationMode."
        $readUri = "https://graph.microsoft.com/$ReadApiVersion/copilot/admin/catalog/packages/$([uri]::EscapeDataString($row.PackageId))"
        $eventParameters = @{
            Audit = $audit
            PackageId = $row.PackageId
            CsvName = $row.Name
            ActionName = $Action
            Phase = "PRECHECK"
        }
        $diagnostics = @{}

        try {
            if ($requiresFoundryRbac -and (ConvertTo-CanonicalPlatform $row.Platform) -eq "Foundry") {
                $rbacEvidence = Assert-FoundryOwner -Row $row
                Add-ActionResult @eventParameters -Result "RBAC_OK" -Message $rbacEvidence
            }

            $response = Invoke-PackageRequest -Method GET -Uri $readUri
            $diagnostics = Get-RequestDiagnostics -Response $response
            $agent = $response.Body | ConvertFrom-Json
            $identityWarning = Assert-PackageIdentity -Agent $agent -Row $row
            $graphName = Get-AgentName -Agent $agent
            $graphStatus = Get-AgentStatus -Agent $agent
            $precheckWarning = $identityWarning

            $plan.Add([pscustomobject]@{
                Row = $row
                Agent = $agent
                ReadUri = $readUri
                GraphName = $graphName
                GraphStatus = $graphStatus
                PrecheckWarning = $precheckWarning
            })

            if ($precheckWarning) {
                Write-Warning $precheckWarning
            }

            $result = if ($Action -eq "Validate") {
                if ($identityWarning) { "VALID_WITH_WARNINGS" } else { "VALID" }
            }
            else {
                "PRECHECK_OK"
            }

            $message = ("Identidad del paquete y estado verificados en Graph. $precheckWarning").Trim()
            Add-ActionResult @eventParameters @diagnostics -GraphName $graphName `
                -PreviousStatus $graphStatus -Result $result -Message $message
        }
        catch {
            if ($_.Exception.Data.Contains("AuditFailure")) {
                throw
            }

            if ($_.Exception.Data.Contains("HttpStatus")) {
                $diagnostics = Get-RequestDiagnostics -ErrorRecord $_
            }

            $preflightFailed = $true
            Add-ActionResult @eventParameters @diagnostics -Result "ERROR" -Message $_.Exception.Message
            Write-Warning "Prevalidacion fallida para el agente $precheckIndex de $($precheckRows.Count) '$($row.PackageId)': $($_.Exception.Message)"

            if ($StopOnError) {
                break
            }
        }
    }

    if ($preflightFailed) {
        if ($Action -ne "Validate") {
            foreach ($item in $plan) {
                Add-ActionResult -Audit $audit -PackageId $item.Row.PackageId -CsvName $item.Row.Name `
                    -ActionName $Action -Phase "EXECUTE" -Result "NOT_PROCESSED" `
                    -Message "Lote cancelado por errores de prevalidacion. No se realizaron cambios."
            }
        }

        $errorSummary = (
            $audit.Results |
                Where-Object { $_.Phase -eq "PRECHECK" -and $_.Result -eq "ERROR" } |
                ForEach-Object { "$($_.PackageId): $($_.Message)" }
        ) -join [Environment]::NewLine

        throw (
            "Fallo la prevalidacion del lote. No se realizo ninguna modificacion." +
            [Environment]::NewLine + $errorSummary +
            [Environment]::NewLine + "Reporte: $reportPath"
        )
    }

    Write-Host "Prevalidacion completada: $($plan.Count) de $agentCount agentes validados en Graph. Modo: $operationMode." -ForegroundColor Green

    if ($Action -eq "Validate") {
        return
    }

    if ($plan.Count -eq 0) {
        Write-Host "No hay agentes elegibles para $Action. No se enviaron solicitudes ni se requiere confirmacion."
        return
    }

    Write-Host "Plan validado: $($plan.Count) agentes para $Action en el tenant $TenantId. Modo: $operationMode." -ForegroundColor Yellow
    $plan | Format-Table -Wrap -Property @(
        @{ Label = "Agente"; Expression = { $_.GraphName }; Width = 24 }
        @{ Label = "ID"; Expression = { $_.Row.PackageId }; Width = 38 }
        @{ Label = "Estado"; Expression = { $_.GraphStatus }; Width = 10 }
    ) | Out-String -Width 80 | Write-Host

    if ($SkipNameValidation) {
        Write-Warning "Se omitio la comparacion de nombres. Las demas comprobaciones de identidad siguen activas."
    }

    if ($Action -eq "Delete") {
        Write-Warning "Delete conserva una ruta del script original que no figura en el indice publico actual. Es una operacion de prueba sin garantia de disponibilidad."

        if (-not $WhatIfPreference) {
            try {
                Confirm-DeleteIntent -AgentCount $plan.Count -ExpectedTenantId $TenantId
            }
            catch {
                foreach ($item in $plan) {
                    Add-ActionResult -Audit $audit -PackageId $item.Row.PackageId -CsvName $item.Row.Name `
                        -ActionName $Action -Phase "EXECUTE" -Result "DECLINED" -Message $_.Exception.Message
                }

                throw
            }
        }
    }

    $executionFailed = $false
    $attemptedIds = [System.Collections.Generic.HashSet[string]]::new()

    foreach ($item in $plan) {
        $row = $item.Row
        $null = $attemptedIds.Add($row.PackageId)
        $eventParameters = @{
            Audit = $audit
            PackageId = $row.PackageId
            CsvName = $row.Name
            GraphName = $item.GraphName
            PreviousStatus = $item.GraphStatus
            ActionName = $Action
        }
        $target = "Agente $($attemptedIds.Count) de $($plan.Count); Tenant=$TenantId; $($item.GraphName) [$($row.PackageId)]"

        Write-Host "${operationMode}: $Action del agente $($attemptedIds.Count) de $($plan.Count) [$($row.PackageId)]."

        if (-not $PSCmdlet.ShouldProcess($target, $Action)) {
            $result = if ($WhatIfPreference) { "WHATIF" } else { "DECLINED" }
            $message = ("No se envio ninguna solicitud de cambio. $($item.PrecheckWarning)").Trim()
            Add-ActionResult @eventParameters -Phase "EXECUTE" -Result $result `
                -CurrentStatus $item.GraphStatus -Message $message
            continue
        }

        $diagnostics = @{}

        try {
            $response = Invoke-PackageRequest -Method GET -Uri $item.ReadUri
            $diagnostics = Get-RequestDiagnostics -Response $response
            $currentAgent = $response.Body | ConvertFrom-Json
            $identityWarning = Assert-PackageIdentity -Agent $currentAgent -Row $row
            $currentStatus = Get-AgentStatus -Agent $currentAgent

            if ($identityWarning) {
                Write-Warning $identityWarning
                Add-ActionResult @eventParameters @diagnostics -Phase "EXECUTE" -Result "IDENTITY_WARNING" `
                    -Message $identityWarning
            }

            if ((Get-AgentName -Agent $currentAgent) -cne $item.GraphName) {
                throw "El nombre de Graph cambio desde la prevalidacion. Revise el plan antes de continuar."
            }

            foreach ($propertyName in @("lastModifiedDateTime", "version")) {
                $originalValue = Get-ObjectPropertyValue -InputObject $item.Agent -PropertyName $propertyName
                $currentValue = Get-ObjectPropertyValue -InputObject $currentAgent -PropertyName $propertyName

                if ($null -ne $originalValue -and $originalValue -cne $currentValue) {
                    throw "El paquete cambio desde la prevalidacion ($propertyName). Ejecute una nueva validacion."
                }
            }

            if (
                ($Action -eq "Block" -and $currentStatus -eq "Blocked") -or
                ($Action -eq "Unblock" -and $currentStatus -eq "Unblocked")
            ) {
                Add-ActionResult @eventParameters @diagnostics -Phase "EXECUTE" -Result "NO_CHANGE" `
                    -CurrentStatus $currentStatus -Message "El paquete ya tiene el estado solicitado. No se envio una escritura."
                continue
            }

            $writeUri = "https://graph.microsoft.com/$WriteApiVersion/copilot/admin/catalog/packages/$([uri]::EscapeDataString($row.PackageId))"
            $method = if ($Action -eq "Delete") { "DELETE" } else { "POST" }

            if ($Action -ne "Delete") {
                $writeUri += "/$($Action.ToLowerInvariant())"
            }

            if ($Action -eq "Delete" -and (ConvertTo-CanonicalPlatform $row.Platform) -eq "Foundry") {
                $rbacEvidence = Assert-FoundryOwner -Row $row
                Add-ActionResult @eventParameters -Phase "EXECUTE" -Result "RBAC_OK" -Message $rbacEvidence
            }

            Add-ActionResult @eventParameters -Phase "EXECUTE" -Result "INTENT" `
                -Message "Se intentara $method. Si no hay resultado posterior, el desenlace es desconocido; verifique antes de reejecutar."

            try {
                $response = Invoke-PackageRequest -Method $method -Uri $writeUri
                $diagnostics = Get-RequestDiagnostics -Response $response
                $acceptedMessage = if ($Action -eq "Delete") {
                    "Graph acepto DELETE. No se verificara la ausencia del paquete automaticamente."
                }
                else {
                    "Graph acepto la solicitud. Pendiente de verificar el estado."
                }
                Add-ActionResult @eventParameters @diagnostics -Phase "EXECUTE" -Result "ACCEPTED" `
                    -Message $acceptedMessage
            }
            catch {
                if ($_.Exception.Data.Contains("AuditFailure") -or $_.Exception.Data.Contains("AuthenticationFailure")) {
                    throw
                }

                $statusCode = Get-HttpStatusCode -ErrorRecord $_

                if ($null -ne $statusCode -and $statusCode -notin @(408, 500, 502, 503, 504)) {
                    throw
                }

                $diagnostics = Get-RequestDiagnostics -ErrorRecord $_
                if ($Action -eq "Delete") {
                    Add-ActionResult @eventParameters @diagnostics -Phase "EXECUTE" -Result "REQUEST_UNCERTAIN" `
                        -Message "Desenlace de DELETE desconocido. No se repetira ni se verificara automaticamente. Revise el reporte y el servicio antes de reejecutar. Detalle: $($_.Exception.Message)"
                    $executionFailed = $true
                    Write-Warning "Resultado de DELETE incierto para '$($row.PackageId)'. No se reenviara ni se consultara el estado automaticamente."
                    if ($StopOnError) {
                        break
                    }
                    continue
                }

                Add-ActionResult @eventParameters @diagnostics -Phase "EXECUTE" -Result "REQUEST_UNCERTAIN" `
                    -Message "No se repetira la escritura. Se comprobara el estado. Detalle: $($_.Exception.Message)"
                Write-Warning "Resultado de escritura incierto para '$($row.PackageId)'. Se verificara sin reenviar la accion."
            }

            if ($Action -eq "Delete") {
                continue
            }

            $verification = Wait-PackageState -Row $row -ReadUri $item.ReadUri
            $diagnostics = $verification.Diagnostics
            $result = if ($verification.Confirmed) { "CONFIRMED" } else { "UNCONFIRMED" }
            Add-ActionResult @eventParameters @diagnostics -Phase "VERIFY" -Result $result `
                -CurrentStatus $verification.CurrentStatus -Message $verification.Message

            if (-not $verification.Confirmed) {
                $executionFailed = $true
                Write-Warning "Estado no confirmado para 1 agente '$($row.PackageId)': $($verification.Message) No reejecute sin revisar el reporte y el servicio."

                if ($StopOnError) {
                    break
                }
            }
        }
        catch {
            if ($_.Exception.Data.Contains("AuditFailure")) {
                throw
            }

            if ($_.Exception.Data.Contains("HttpStatus")) {
                $diagnostics = Get-RequestDiagnostics -ErrorRecord $_
            }

            $executionFailed = $true
            Add-ActionResult @eventParameters @diagnostics -Phase "EXECUTE" -Result "ERROR" -Message $_.Exception.Message
            Write-Warning "ERROR: $Action '$($row.PackageId)' - $($_.Exception.Message)"

            if ($StopOnError) {
                break
            }
        }
    }

    foreach ($item in $plan) {
        if (-not $attemptedIds.Contains($item.Row.PackageId)) {
            Add-ActionResult -Audit $audit -PackageId $item.Row.PackageId -CsvName $item.Row.Name `
                -ActionName $Action -Phase "EXECUTE" -Result "NOT_PROCESSED" `
                -Message "No se intento la accion porque el procesamiento se detuvo antes."
        }
    }

    if ($executionFailed) {
        throw "La operacion de $agentCount agentes termino con errores o estados sin confirmar. Una escritura aceptada puede haberse aplicado aunque la lectura aun no lo refleje. No repita cambios sin comprobar el estado. No hay rollback automatico. Revise $reportPath."
    }
}
finally {
    if ($requestSettingsChanged) {
        Set-MgRequestContext -MaxRetry $previousRetry -ClientTimeout $previousTimeout `
            -WhatIf:$false -Confirm:$false | Out-Null
    }
    if ($Action -eq "Validate") {
        Show-ValidateOperationMatrix -Context $context -Rows @($normalizedRows) `
            -Audit $audit -PreflightFailed $preflightFailed
    }
    Write-Host ""
    $lastResults = @($audit.Results |
        Group-Object PackageId |
        ForEach-Object { $_.Group[-1] })
    if ($VerifyDeleteOnly) {
        Write-Host "Resumen de Delete (solo verificacion): leidos $agentCount agentes del reporte anterior; no se enviaron escrituras."
    }
    else {
        Write-Host "Resumen de $Action ($operationMode): leidos $agentCount agentes del CSV; validados en Graph: $($plan.Count) agentes."
        if ($Action -eq "Delete") {
            Write-Host "Delete sin verificacion posterior automatica: ACCEPTED no confirma ausencia; REQUEST_UNCERTAIN indica desenlace desconocido."
        }
    }
    foreach ($resultGroup in ($lastResults | Group-Object Result | Sort-Object Name)) {
        Write-Host "Resultado $($resultGroup.Name): $($resultGroup.Count) agentes."
    }
    Write-Host "Reporte incremental de $agentCount agentes: $reportPath"
    $lastResults |
        Format-Table -Wrap -Property @(
            @{
                Label = "Agente"
                Expression = {
                    $name = if ($_.GraphName) { $_.GraphName } else { $_.CsvName }
                    "$name`n$($_.PackageId)"
                }
                Width = 38
            }
            @{ Label = "Resultado"; Expression = { $_.Result }; Width = 19 }
            @{ Label = "HTTP"; Expression = { $_.HttpStatus }; Width = 4 }
        ) | Out-String -Width 80 | Write-Host
    foreach ($result in ($lastResults | Where-Object Result -in @("ERROR", "UNCONFIRMED", "REQUEST_UNCERTAIN"))) {
        Write-Host "Detalle [$($result.PackageId)] ($($result.Phase)): $($result.Message)"
    }
}