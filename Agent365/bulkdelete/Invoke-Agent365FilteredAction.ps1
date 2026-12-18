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
- Acepta Title ID P_ y T_ exactos en las plataformas elegibles.
- Consulta cada package antes de mutarlo.
- Compara el Name del CSV con el package actual.
- Advierte si Graph omite la identidad Entra; rechaza identidades diferentes.
- Permite Validate, Block y Unblock para Copilot Studio y Agent Builder.
- Delete solo admite Copilot Studio mediante la API de Power Platform.
- Omite y audita las demas plataformas, incluida Foundry, sin consultas ni cambios.
- Soporta -WhatIf.
- DELETE requiere -ConfirmDelete.
- DELETE requiere que el usuario escriba la palabra DELETE como confirmación.
- DELETE no requiere bloqueo previo del paquete.
- Persiste un reporte incremental, incluso con -WhatIf.
- Validate, Block y Delete exportan inventarios separados por resultado y comando.
- Limita la frecuencia y procesa bloques configurables sin usar Graph $batch.
- Permite reanudar solo entradas sin un intento previo de escritura.
- Verifica el estado despues de Block y Unblock; Delete no tiene verificacion posterior automatica.
- Reintenta solo lecturas transitorias, nunca escrituras.
- Delete elimina permanentemente el agente y tambien su identidad Entra asociada
  (o el registro de aplicacion heredado).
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
Validate, Delete y VerifyDeleteOnly solicitan CopilotPackages.Read.All; Block y Unblock
requieren CopilotPackages.ReadWrite.All y autenticacion Delegated. Delete requiere
MSAL.PS, -PowerPlatformClientId y autenticacion delegada separada, con
CopilotStudio.AdminActions.Invoke concedido a la aplicacion Power Platform API.
El usuario debe ser administrador global, de IA o de Power Platform. El servicio
comprueba el rol; este script no lo verifica ni concede permisos.
Con -WhatIf no se modifican agentes, pero se escribe el reporte.
La carpeta Results se crea junto al script si no existe.
ReportFolder permite otra ruta; sus carpetas faltantes se crean.

Delete usa la guia admin-api-delete: api-version=1 y HTTP 204. La referencia
describe api-version=2024-10-01 y HTTP 200; no se presupone que 200 confirme
el resultado de la version 1. Un 504 puede continuar en segundo plano.
El export es la fuente de la asociacion Environment Id/Bot Id al Title ID;
Graph no confirma esa asociacion. Revise independientemente el export antes de
eliminar. Graph debe corroborar la identidad Entra y el nombre del paquete.
Referencia: https://learn.microsoft.com/en-us/microsoft-copilot-studio/admin-api-delete
Ejemplos P_/T_: https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/copilotpackagedetail-get
VerifyDeleteOnly permite verificar explicitamente desde DeleteReportPath sin escrituras:
exige tres rondas consecutivas con HTTP 404 en v1.0 y beta para corroborar
ausencia historica del catalogo Graph, no eliminacion en Power Platform ni purga.
No acepta reportes nuevos de Power Platform.

Ejecute primero:
  -Action Validate

Después:
  -Action Block -WhatIf

Después:
  -Action Block

Para eliminar, simule primero:
  -Action Delete -ConfirmDelete -PowerPlatformClientId <GUID> -WhatIf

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

    [Parameter(ParameterSetName = "Execute")]
    [guid]$PowerPlatformClientId,

    [switch]$AllowAnyInputCount,

    [switch]$SkipNameValidation,

    [switch]$StopOnError,

    [Parameter(ParameterSetName = "Execute")]
    [ValidateScript({
        if (-not (Test-Path -LiteralPath $_ -PathType Leaf)) {
            throw "No existe el reporte para reanudar: $_"
        }
        return $true
    })]
    [string]$ResumeReportPath,

    [ValidateRange(1, 10000)]
    [int]$BatchSize = 50,

    [ValidateRange(0, 3600)]
    [int]$BatchPauseSeconds = 5,

    [ValidateRange(0, 60)]
    [int]$RequestIntervalSeconds = 1,

    [ValidateRange(30, 86400)]
    [int]$VerificationTimeoutSeconds = 300,

    [ValidateNotNullOrEmpty()]
    [string]$ReportFolder = (Join-Path $PSScriptRoot "Results")
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$graphAuthenticationState = @{ Failure = $null }
$azureAuthenticationState = @{ LoginAttempted = $false; Failure = $null }
$throttleState = @{ Failure = $null }
$serviceFailureState = @{ Failure = $null }

$IdColumn = "Title ID"
$NameColumn = "Name"

function Wait-RequestInterval {
    if ($throttleState.Failure -or $serviceFailureState.Failure) {
        $message = if ($throttleState.Failure) { $throttleState.Failure } else { $serviceFailureState.Failure }
        $exception = [System.InvalidOperationException]::new($message)
        $exception.Data["ServiceFailure"] = $true
        throw $exception
    }
    if ($RequestIntervalSeconds -gt 0) {
        Start-Sleep -Seconds $RequestIntervalSeconds
    }
}

function Stop-ForThrottling {
    param([string]$Service, [double]$RetryAfterSeconds)

    $delay = [math]::Ceiling([math]::Max(0, $RetryAfterSeconds))
    $message = "$Service devolvio HTTP 429. Se detienen las solicitudes de esta ejecucion."
    if ($delay -gt 0) {
        $message += " Espere al menos $delay segundos antes de reanudar."
    }
    else {
        $message += " Espere antes de reanudar; no se recibio Retry-After verificable."
    }
    $throttleState.Failure = $message
    if ($delay -gt 0 -and $delay -le 30) {
        Write-Warning "$message Pausa antes de finalizar: $delay segundos."
        Start-Sleep -Seconds $delay
    }
    $exception = [System.InvalidOperationException]::new($message)
    $exception.Data["ThrottleFailure"] = $true
    $exception.Data["HttpStatus"] = 429
    throw $exception
}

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

function Test-SupportedPlatform {
    param([string]$Platform)

    return (ConvertTo-CanonicalPlatform $Platform) -in @(
        "Copilot Studio", "Microsoft 365 Copilot Agent Builder"
    )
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

    Wait-RequestInterval
    $output = @(& $command.Source @Arguments --output json --only-show-errors 2>&1)
    if ($LASTEXITCODE -ne 0) {
        $detail = $output -join [Environment]::NewLine
        if ($detail -match '(?i)\b(429|TooManyRequests)\b') {
            Stop-ForThrottling -Service "Azure CLI" -RetryAfterSeconds 0
        }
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
            Wait-RequestInterval
            $page = Invoke-RestMethod -Method GET -Uri $uri.AbsoluteUri -Headers $headers `
                -TimeoutSec 60 -MaximumRedirection 0 -ErrorAction Stop
        }
        catch {
            $status = Get-HttpStatusCode -ErrorRecord $_
            if ($status -eq 429) {
                $armResponse = Get-ObjectPropertyValue -InputObject $_.Exception -PropertyName "Response"
                $armDelay = 0
                if ($armResponse -is [System.Net.Http.HttpResponseMessage]) {
                    $retryAfter = $armResponse.Headers.RetryAfter
                    if ($null -ne $retryAfter -and $null -ne $retryAfter.Delta) {
                        $armDelay = $retryAfter.Delta.TotalSeconds
                    }
                    elseif ($null -ne $retryAfter -and $null -ne $retryAfter.Date) {
                        $armDelay = ($retryAfter.Date - [DateTimeOffset]::UtcNow).TotalSeconds
                    }
                }
                Stop-ForThrottling -Service "Azure Resource Manager" -RetryAfterSeconds $armDelay
            }
            if ($status -in @(500, 502, 503, 504)) {
                $serviceFailureState.Failure = "Azure Resource Manager devolvio HTTP $status; se detienen las solicitudes de esta ejecucion."
            }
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

    $matrix = foreach ($platform in @(
        @{ Label = "Agent Builder"; Platform = "Microsoft 365 Copilot Agent Builder" }
        @{ Label = "Copilot Studio"; Platform = "Copilot Studio" }
        @{ Label = "Foundry"; Platform = "Foundry" }
    )) {
        $supported = Test-SupportedPlatform $platform.Platform
        [pscustomobject]@{
            Plataforma = $platform.Label
            Validate = $(if ($supported) { $readState } else { "Omitido" })
            Block = $(if ($supported) { $writeState } else { "Omitido" })
            Unblock = $(if ($supported) { $writeState } else { "Omitido" })
            Delete = $(if ($platform.Platform -eq "Copilot Studio") { "PP separado" } else { "Omitido" })
        }
    }

    Write-Host ""
    Write-Host "Operaciones segun sesion validada y politica del script" -ForegroundColor Cyan
    Write-Host "OAuth Graph: lectura=$hasReadScope; escritura=$hasWriteScope; AuthType=$authType."
    Write-Host "RBAC Microsoft 365: no verificado (Get-MgContext no expone esos roles)."
    Write-Host "Foundry: omitido por politica del script; no se consulta Azure ni se valida RBAC."
    $matrix | Format-Table -Wrap -Property @(
        @{ Expression = "Plataforma"; Width = 16 }
        @{ Expression = "Validate"; Width = 14 }
        @{ Expression = "Block"; Width = 13 }
        @{ Expression = "Unblock"; Width = 13 }
        @{ Expression = "Delete"; Width = 14 }
    ) | Out-String -Width 80 | Write-Host
    Write-Host "Sin RW: falta CopilotPackages.ReadWrite.All. Delegated req: requiere sesion Delegated."
    Write-Host "Intentable: prerrequisitos detectados; no garantiza autorizacion del servicio."
    Write-Host "Delete requiere autenticacion y permisos separados en Power Platform; el rol no se verifica aqui."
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

function Show-ExecutionSummary {
    param(
        [Parameter(Mandatory)][string]$ActionName,
        [Parameter(Mandatory)][object[]]$LastResults
    )

    $summary = [System.Collections.Generic.List[object]]::new()
    $summary.Add([pscustomobject]@{ Concepto = "Total de agentes del CSV"; Agentes = $LastResults.Count })
    $remainingResults = $LastResults
    if ($ActionName -eq "Validate") {
        $validated = @($LastResults | Where-Object Result -in @("VALID", "VALID_WITH_WARNINGS"))
        $summary.Add([pscustomobject]@{ Concepto = "Validados en Graph"; Agentes = $validated.Count })
        $summary.Add([pscustomobject]@{
            Concepto = "Disponibles para intentar Block (no bloqueados)"
            Agentes = @($validated | Where-Object PreviousStatus -eq "Unblocked").Count
        })
        $summary.Add([pscustomobject]@{
            Concepto = "Ya bloqueados (validados)"
            Agentes = @($validated | Where-Object PreviousStatus -eq "Blocked").Count
        })
        $summary.Add([pscustomobject]@{
            Concepto = "De los validados, con advertencias"
            Agentes = @($validated | Where-Object Result -eq "VALID_WITH_WARNINGS").Count
        })
        $remainingResults = @($LastResults | Where-Object Result -notin @("VALID", "VALID_WITH_WARNINGS"))
    }

    $labels = @{
        CONFIRMED = "Bloqueos confirmados"
        NO_CHANGE = "Ya bloqueados (sin cambios)"
        WHATIF = "Simulados (sin cambios)"
        DECLINED = "No autorizados por el operador"
        ERROR = "Con errores"
        UNCONFIRMED = "Estado sin confirmar"
        REQUEST_UNCERTAIN = "Solicitud con desenlace incierto"
        ACCEPTED = "Solicitud aceptada, sin confirmar"
        INTENT = "Intento sin resultado final"
        IDENTITY_WARNING = "Advertencia sin resultado final"
        SKIPPED_PLATFORM = "Omitidos por plataforma"
        PREVIOUSLY_ATTEMPTED = "Omitidos por intento previo"
        PLANNED = "No procesados"
        PRECHECK_OK = "No procesados"
        NOT_PROCESSED = "No procesados"
    }
    foreach ($group in @($remainingResults | Group-Object {
        if ($labels.ContainsKey($_.Result)) { $labels[$_.Result] } else { $_.Result }
    } | Sort-Object Name)) {
        $summary.Add([pscustomobject]@{ Concepto = $group.Name; Agentes = $group.Count })
    }

    Write-Host ""
    Write-Host "Tabla resumen de $ActionName" -ForegroundColor Cyan
    if ($ActionName -eq "Validate") {
        Write-Host "Disponible significa validado y no bloqueado; no garantiza autorizacion de Block."
        Write-Host "Si hubo errores de prevalidacion, el lote no puede ejecutar cambios."
    }
    $summary | Format-Table -Wrap -Property @(
        @{ Expression = "Concepto"; Width = 54 }
        @{ Expression = "Agentes"; Width = 10; Alignment = "Right" }
    ) | Out-String -Width 80 | Write-Host
}

function Export-ActionInventories {
    param(
        [Parameter(Mandatory)][object[]]$Inventory,
        [Parameter(Mandatory)][object[]]$NormalizedRows,
        [Parameter(Mandatory)][object]$Audit
    )

    $prefix = if ($Action -eq "Validate") { "Validation" } else { "Action" }
    $classification = if ($Action -eq "Validate") {
        @{ Results = @("VALID", "VALID_WITH_WARNINGS"); Passed = "Validados"; Other = "NoValidados" }
    }
    elseif ($WhatIfPreference) {
        @{ Results = @("WHATIF"); Passed = "Simulados"; Other = "NoSimulados" }
    }
    elseif ($Action -eq "Block") {
        @{ Results = @("CONFIRMED", "NO_CHANGE"); Passed = "Confirmados"; Other = "NoConfirmados" }
    }
    else {
        @{ Results = @("ACCEPTED"); Passed = "Aceptados"; Other = "NoAceptados" }
    }
    $latest = @{}
    $lastError = ""
    foreach ($event in $Audit.Results) {
        $latest[$event.PackageId] = $event
        if ($event.Result -eq "ERROR") {
            $lastError = $event.Message
        }
    }
    $passedRows = [System.Collections.Generic.List[object]]::new()
    $otherRows = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $Inventory.Count; $index++) {
        $event = $latest[$NormalizedRows[$index].PackageId]
        $passed = $null -ne $event -and $event.Result -in $classification.Results
        $result = if ($null -eq $event -or $event.Result -in @("PLANNED", "PRECHECK_OK")) { "NOT_PROCESSED" } else { $event.Result }
        $reason = if ($result -eq "NOT_PROCESSED") {
            "No se completo $Action para este agente: la ejecucion se detuvo antes. Revise el reporte incremental. $lastError".Trim()
        }
        else {
            $event.Message
        }
        $row = $Inventory[$index].PSObject.Copy()
        $row | Add-Member -NotePropertyName "${prefix}Result" -NotePropertyValue $result -Force
        $row | Add-Member -NotePropertyName "${prefix}Reason" -NotePropertyValue $reason -Force
        $row | Add-Member -NotePropertyName "${prefix}RunId" -NotePropertyValue $Audit.RunId -Force
        if ($Action -ne "Validate") {
            $row | Add-Member -NotePropertyName ActionCommand -NotePropertyValue $Action -Force
        }
        if ($passed) {
            $passedRows.Add($row)
        }
        else {
            $otherRows.Add($row)
        }
    }

    $basePath = Join-Path (Split-Path -Parent $Audit.ReportPath) ([System.IO.Path]::GetFileNameWithoutExtension($Audit.ReportPath))
    foreach ($output in @(
        @{ Label = $classification.Passed; Rows = $passedRows }
        @{ Label = $classification.Other; Rows = $otherRows }
    )) {
        $path = "$basePath-$($output.Label).csv"
        try {
            $csv = if ($output.Rows.Count -gt 0) {
                $output.Rows.ToArray() | ConvertTo-Csv -NoTypeInformation
            }
            else {
                $row | ConvertTo-Csv -NoTypeInformation | Select-Object -First 1
            }
            $csv | Set-Content -LiteralPath $path -Encoding utf8 -WhatIf:$false -Confirm:$false
        }
        catch {
            throw [System.IO.IOException]::new(
                "No se pudo guardar el inventario '$path'. El reporte incremental se conserva en '$($Audit.ReportPath)'. Detalle: $($_.Exception.Message)",
                $_.Exception
            )
        }
        Write-Host "Inventario $($output.Label): $($output.Rows.Count) agentes. Archivo: $path"
    }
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
        Account        = $Audit.Account
        InputHash      = $Audit.InputHash
        ResumeReport   = $Audit.ResumeReport
        ReadApiVersion = $ReadApiVersion
        WriteApiVersion = $WriteApiVersion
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
        if (-not $VerifyDeleteOnly -and -not $ApiVersion) { $ApiVersion = "1" }
        $entry | Add-Member -NotePropertyName ApiVersion -NotePropertyValue $ApiVersion
        $entry | Add-Member -NotePropertyName VerificationAttempt -NotePropertyValue $VerificationAttempt
        $entry | Add-Member -NotePropertyName VerificationRound -NotePropertyValue $VerificationRound
        $entry | Add-Member -NotePropertyName Consecutive404 -NotePropertyValue $Consecutive404
        $entry | Add-Member -NotePropertyName SourceReport -NotePropertyValue $DeleteReportPath
        $entry | Add-Member -NotePropertyName CsvPlatform -NotePropertyValue $Audit.Platforms[$PackageId]
        $entry | Add-Member -NotePropertyName DeleteBackend -NotePropertyValue $(if ($VerifyDeleteOnly) { "GraphHistoricalVerification" } else { "PowerPlatform" })
        $entry | Add-Member -NotePropertyName EnvironmentId -NotePropertyValue $Audit.Environments[$PackageId]
        $entry | Add-Member -NotePropertyName BotId -NotePropertyValue $Audit.Bots[$PackageId]
        $entry | Add-Member -NotePropertyName EntraAgentId -NotePropertyValue $Audit.Identities[$PackageId]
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
        "DELETE eliminara permanentemente $AgentCount agentes de Copilot Studio y sus identidades Entra asociadas (o registros de aplicacion heredados). La asociacion del CSV no se verifica contra Power Platform."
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
    $readOnly = $Action -in @("Validate", "Delete") -or $VerifyDeleteOnly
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

function Get-PowerPlatformDelegatedToken {
    param([Parameter(Mandatory)][object]$GraphContext)

    if ((Get-ObjectPropertyValue -InputObject $GraphContext -PropertyName "AuthType") -ne "Delegated") {
        throw "Delete requiere que Graph y Power Platform utilicen la misma cuenta delegada."
    }
    if ($PowerPlatformClientId -eq [guid]::Empty) {
        throw "Delete requiere -PowerPlatformClientId de una aplicacion existente."
    }
    if (-not (Get-Module -ListAvailable -Name "MSAL.PS")) {
        throw "Delete requiere el modulo MSAL.PS instalado y CopilotStudio.AdminActions.Invoke delegado concedido a la aplicacion."
    }
    Import-Module MSAL.PS -ErrorAction Stop
    Write-Host "Power Platform requiere CopilotStudio.AdminActions.Invoke delegado y un administrador global, de IA o de Power Platform. El servicio verifica el rol."
    try {
        $auth = Get-MsalToken -ClientId $PowerPlatformClientId.ToString() -TenantId $TenantId.ToString() `
            -Scopes "https://api.powerplatform.com/CopilotStudio.AdminActions.Invoke" -Interactive -ErrorAction Stop
    }
    catch {
        throw "No se pudo obtener autenticacion delegada Power Platform. Revise inicio de sesion, consentimiento y configuracion de la aplicacion."
    }
    $account = Get-ObjectPropertyValue -InputObject $auth -PropertyName "Account"
    $username = if ($null -ne $account) { ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $account -PropertyName "Username") } else { "" }
    $graphAccount = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $GraphContext -PropertyName "Account")
    $tokenTenant = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $auth -PropertyName "TenantId")
    $scopes = @(Get-ObjectPropertyValue -InputObject $auth -PropertyName "Scopes")
    $token = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $auth -PropertyName "AccessToken")
    $expires = Get-ObjectPropertyValue -InputObject $auth -PropertyName "ExpiresOn"
    if (-not $token -or $tokenTenant -ne $TenantId.ToString() -or -not $username -or
        -not $graphAccount -or $username -ine $graphAccount -or
        ("CopilotStudio.AdminActions.Invoke" -notin $scopes -and
         "https://api.powerplatform.com/CopilotStudio.AdminActions.Invoke" -notin $scopes) -or
        $null -eq $expires -or [datetimeoffset]$expires -le [datetimeoffset]::UtcNow.AddMinutes(1)) {
        throw "La autenticacion Power Platform no corresponde al tenant, cuenta Graph, permiso delegado o vigencia requeridos."
    }
    return $auth
}

function New-PowerPlatformHttpClient {
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [System.Net.Http.HttpClient]::new($handler, $true)
    $client.Timeout = [timespan]::FromSeconds(60)
    return $client
}

function Invoke-PowerPlatformDelete {
    param([Parameter(Mandatory)][object]$Row, [Parameter(Mandatory)][object]$Authentication)

    if ([datetimeoffset]$Authentication.ExpiresOn -le [datetimeoffset]::UtcNow.AddMinutes(1)) {
        throw "La autenticacion Power Platform expiro; no se envio DELETE."
    }
    $environment = [uri]::EscapeDataString($Row.EnvironmentId)
    $bot = [uri]::EscapeDataString($Row.BotId)
    # La guia documenta version 1/204; la referencia 2024-10-01/200. No intercambiar contratos.
    $uri = "https://api.powerplatform.com/copilotstudio/environments/$environment/bots/$bot/api/botAdminOperations?api-version=1"
    $clientRequestId = [guid]::NewGuid().ToString()
    $client = New-PowerPlatformHttpClient
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Delete, $uri)
    $request.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new("Bearer", $Authentication.AccessToken)
    $request.Headers.Add("client-request-id", $clientRequestId)
    $response = $null
    try {
        Wait-RequestInterval
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        $status = [int]$response.StatusCode
        $values = $null
        $requestId = if ($response.Headers.TryGetValues("request-id", [ref]$values)) { @($values)[0] } else { "" }
        if ($status -eq 204) {
            return [pscustomobject]@{ HttpStatus = $status; RequestId = $requestId; ClientRequestId = $clientRequestId }
        }
        $message = "Power Platform devolvio HTTP $status. No se repite DELETE."
        if ($status -eq 429) {
            $retryAfter = $response.Headers.RetryAfter
            $delay = 0
            if ($null -ne $retryAfter) {
                if ($null -ne $retryAfter.Delta) {
                    $delay = [math]::Ceiling($retryAfter.Delta.TotalSeconds)
                }
                elseif ($null -ne $retryAfter.Date) {
                    $delay = [math]::Ceiling(($retryAfter.Date - [datetimeoffset]::UtcNow).TotalSeconds)
                }
            }
            $message += if ($delay -gt 0) {
                " Se detienen las solicitudes; espere al menos $delay segundos antes de reanudar."
            } else {
                " Se detienen las solicitudes; espere antes de reanudar. No se recibio Retry-After verificable."
            }
            $throttleState.Failure = $message
        }
        $exception = [System.InvalidOperationException]::new($message)
        $exception.Data["HttpStatus"] = $status
        $exception.Data["RequestId"] = $requestId
        $exception.Data["ClientRequestId"] = $clientRequestId
        throw $exception
    }
    catch {
        if ($_.Exception.Data.Contains("HttpStatus")) { throw }
        $exception = [System.InvalidOperationException]::new("No se obtuvo una respuesta verificable de Power Platform; el resultado puede ser incierto.")
        $exception.Data["ClientRequestId"] = $clientRequestId
        throw $exception
    }
    finally {
        if ($null -ne $response) { $response.Dispose() }
        $request.Dispose()
        $client.Dispose()
    }
}

function Invoke-PackageRequest {
    param(
        [Parameter(Mandatory)]
        [ValidateSet("GET", "POST")]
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
            Wait-RequestInterval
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

            if ($httpStatus -eq 429) {
                Stop-ForThrottling -Service "Microsoft Graph" -RetryAfterSeconds $delay
            }
            if ($Method -eq "GET" -and $httpStatus -in @(500, 502, 503, 504)) {
                $serviceFailureState.Failure = "Microsoft Graph devolvio HTTP $httpStatus despues de los reintentos; se detienen las solicitudes de esta ejecucion."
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
            if ($Action -eq "Delete" -and -not $VerifyDeleteOnly) {
                throw "Delete exige corroborar agentIdentityId del CSV en Graph; Graph no devolvio la identidad."
            }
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
    $effectiveTimeout = $VerificationTimeoutSeconds + (6 * $Items.Count * $RequestIntervalSeconds)
    $deadline = $startedAt.AddSeconds($effectiveTimeout)
    $confirmedCount = 0
    $failedCount = 0
    $attempts = 0
    $round = 0
    $updateProgress = {
        $elapsed = [math]::Max(0, [int]((Get-Date) - $startedAt).TotalSeconds)
        $status = "Tiempo: $elapsed/$effectiveTimeout s | Ronda: $round | Intentos GET: $attempts | Confirmados: $confirmedCount/$($Items.Count) agentes | Pendientes: $($pending.Count) | Sin confirmar: $failedCount"
        Write-Progress -Id 365 -Activity "Verificando eliminacion de $($Items.Count) agentes" `
            -Status $status -PercentComplete ([math]::Min(100, 100 * $elapsed / $effectiveTimeout)) `
            -SecondsRemaining ([math]::Max(0, $effectiveTimeout - $elapsed))
    }

    Write-Host "Verificacion conjunta de $($Items.Count) agentes durante un maximo de $effectiveTimeout segundos, sin repetir DELETE. Se requieren 3 rondas consecutivas con HTTP 404 en v1.0 y beta."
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
                if ($throttleState.Failure -or $serviceFailureState.Failure) {
                    if ($throttleState.Failure) { throw $throttleState.Failure }
                    throw $serviceFailureState.Failure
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
            $message = "Eliminacion sin confirmar al alcanzar el limite de $effectiveTimeout segundos. Intentos: $($entry.Attempts); rondas consecutivas con ausencia en ambas versiones: $($entry.Consecutive404)/3; discrepancia actual: $($entry.Discrepancy). Consulte el estado posteriormente sin repetir DELETE."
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

$inputHash = ""
$resumeExcluded = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

if ($VerifyDeleteOnly -and ($Action -ne "Delete" -or $WhatIfPreference)) {
    throw "VerifyDeleteOnly requiere -Action Delete y no admite -WhatIf; siempre es de solo lectura."
}

if ($VerifyDeleteOnly) {
    $DeleteReportPath = (Resolve-Path -LiteralPath $DeleteReportPath).Path
    $sourceEvents = @(Import-Csv -LiteralPath $DeleteReportPath)
    if ($sourceEvents.Count -eq 0) {
        throw "El reporte anterior no contiene registros."
    }
    if (@($sourceEvents | Where-Object {
        (ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $_ -PropertyName "DeleteBackend")) -eq "PowerPlatform"
    }).Count -gt 0) {
        throw "VerifyDeleteOnly solo verifica ausencia historica en Graph; no verifica eliminaciones Power Platform."
    }
    Write-Warning "VerifyDeleteOnly comprueba solo ausencia historica del catalogo Graph, no eliminacion en Power Platform ni identidad Entra."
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
            $event.Action -ne "Delete" -or [string]::IsNullOrWhiteSpace($event.PackageId)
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
            if ($group.Name -notmatch "^[PT]_[A-Za-z0-9-]+$") {
                throw "El reporte anterior debe corresponder al tenant esperado, a Delete y a PackageId validos."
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
$inputHash = (Get-FileHash -LiteralPath $resolvedCsvPath -Algorithm SHA256).Hash

$rows = @(
    Import-Csv -LiteralPath $resolvedCsvPath
)
if ((Get-FileHash -LiteralPath $resolvedCsvPath -Algorithm SHA256).Hash -ne $inputHash) {
    throw "El CSV cambio durante la lectura; vuelva a iniciar con un archivo estable."
}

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
        EnvironmentId = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $row -PropertyName "Environment Id")
        BotId = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $row -PropertyName "Bot Id")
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
            (Test-SupportedPlatform $_.Platform) -and $_.PackageId -notmatch "^[PT]_[A-Za-z0-9-]+$"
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

$emptyNames = @($normalizedRows | Where-Object { [string]::IsNullOrWhiteSpace($_.Name) })

if ($emptyNames.Count -gt 0) {
    throw "El CSV contiene nombres vacios. Revise el export antes de continuar."
}

if ($ResumeReportPath) {
    if ($Action -eq "Validate") {
        throw "ResumeReportPath solo admite Block, Unblock o Delete."
    }
    $ResumeReportPath = (Resolve-Path -LiteralPath $ResumeReportPath).Path
    $resumeEvents = @(Import-Csv -LiteralPath $ResumeReportPath)
    if ($resumeEvents.Count -eq 0) {
        throw "El reporte para reanudar esta vacio."
    }
    foreach ($column in @("RunId", "TenantId", "InputHash", "PackageId", "Action", "Phase", "Result")) {
        if ($column -notin $resumeEvents[0].PSObject.Properties.Name) {
            throw "El reporte para reanudar no contiene '$column'; no se puede comprobar su procedencia."
        }
    }
    $runIds = @($resumeEvents.RunId | Select-Object -Unique)
    if ($runIds.Count -ne 1 -or [string]::IsNullOrWhiteSpace($runIds[0])) {
        throw "El reporte para reanudar debe contener un unico RunId."
    }
    $inputIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $normalizedRows) { $null = $inputIds.Add($row.PackageId) }
    $plannedIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($event in $resumeEvents) {
        $eventTenant = [guid]::Empty
        if (
            -not [guid]::TryParse($event.TenantId, [ref]$eventTenant) -or $eventTenant -ne $TenantId -or
            $event.Action -ne $Action -or $event.InputHash -ne $inputHash -or
            -not $inputIds.Contains($event.PackageId) -or -not $event.Phase -or -not $event.Result
        ) {
            throw "El reporte para reanudar no coincide con el CSV intacto, tenant o accion, o contiene eventos incompletos."
        }
        if ($event.Phase -eq "PLAN" -and $event.Result -eq "PLANNED") {
            if (-not $plannedIds.Add($event.PackageId)) {
                throw "El reporte para reanudar contiene planes duplicados."
            }
        }
        if ($event.Result -in @("INTENT", "PREVIOUSLY_ATTEMPTED")) {
            $null = $resumeExcluded.Add($event.PackageId)
        }
    }
    if ($plannedIds.Count -ne $inputIds.Count) {
        throw "El reporte para reanudar no contiene el plan completo del CSV."
    }
}
}

if ($Action -in @("Block", "Unblock") -and -not $VerifyDeleteOnly -and $WriteApiVersion -ne "beta") {
    throw "Las acciones de escritura de este script requieren -WriteApiVersion beta."
}

if ($Action -eq "Delete" -and -not $VerifyDeleteOnly -and -not $ConfirmDelete) {
    throw "DELETE requiere -ConfirmDelete, incluso con -WhatIf."
}
if ($Action -eq "Delete" -and -not $VerifyDeleteOnly -and $SkipNameValidation) {
    throw "Delete requiere comparar exactamente el nombre; no admite -SkipNameValidation."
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
    $agentsOutsideScope = @($normalizedRows | Where-Object {
        if ($Action -eq "Delete") { (ConvertTo-CanonicalPlatform $_.Platform) -ne "Copilot Studio" }
        else { -not (Test-SupportedPlatform $_.Platform) }
    })
    if ($agentsOutsideScope.Count -gt 0) {
        $platformsOutsideScope = ($agentsOutsideScope.Platform | Sort-Object -Unique) -join ", "
        Write-Warning (
            "Plataformas fuera del alcance del script: $($agentsOutsideScope.Count) de $agentCount agentes del CSV ($platformsOutsideScope). " +
            "Delete solo procesa Copilot Studio; Validate, Block y Unblock tambien admiten Agent Builder. " +
            "Se omiten las demas plataformas sin consultar Graph ni Azure. Esta es una politica del script, no una restriccion de Graph."
        )
    }
    $duplicateTargets = @{}
    if ($Action -eq "Delete") {
        foreach ($group in @($normalizedRows | Where-Object { $_.EnvironmentId -and $_.BotId } | Group-Object { "$($_.EnvironmentId)|$($_.BotId)" } | Where-Object Count -gt 1)) {
            foreach ($duplicateRow in $group.Group) { $duplicateTargets[$duplicateRow.PackageId] = $true }
        }
        foreach ($group in @($normalizedRows | Where-Object { $_.EntraAgentId } | Group-Object EntraAgentId | Where-Object Count -gt 1)) {
            foreach ($duplicateRow in $group.Group) { $duplicateTargets[$duplicateRow.PackageId] = $true }
        }
    }
    $skipReasons = @{}
    foreach ($row in $normalizedRows) {
        if ($Action -eq "Delete" -and (ConvertTo-CanonicalPlatform $row.Platform) -eq "Copilot Studio") {
            $botGuid = [guid]::Empty
            $entraGuid = [guid]::Empty
            $reason = if (-not $row.EnvironmentId -or -not $row.BotId -or -not $row.EntraAgentId) {
                "Faltan Environment Id, Bot Id o Entra agent ID; no se puede eliminar de forma segura."
            } elseif ($row.EnvironmentId -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,127}$' -or
                $row.BotId -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' -or
                $row.EntraAgentId -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' -or
                -not [guid]::TryParse($row.BotId, [ref]$botGuid) -or $botGuid -eq [guid]::Empty -or
                -not [guid]::TryParse($row.EntraAgentId, [ref]$entraGuid) -or $entraGuid -eq [guid]::Empty) {
                "Environment Id, Bot Id o Entra agent ID tienen formato invalido."
            } elseif ($duplicateTargets.ContainsKey($row.PackageId)) {
                "Environment Id/Bot Id o Entra agent ID aparecen en varias filas; destino ambiguo."
            } else { "" }
            if ($reason) { $skipReasons[$row.PackageId] = $reason }
        }
    }
    $precheckRows = @($normalizedRows | Where-Object {
        if ($Action -eq "Delete") {
            (ConvertTo-CanonicalPlatform $_.Platform) -eq "Copilot Studio" -and -not $skipReasons.ContainsKey($_.PackageId)
        } else { Test-SupportedPlatform $_.Platform }
    })
    Write-Host "${Action}: $($precheckRows.Count) agentes elegibles; $($agentsOutsideScope.Count) agentes omitidos por plataforma."
}

$precheckRows = @($precheckRows | Where-Object { -not $resumeExcluded.Contains($_.PackageId) })
if ($ResumeReportPath) {
    Write-Host "Reanudacion: $($resumeExcluded.Count) agentes con intentos previos excluidos; $($precheckRows.Count) pendientes elegibles. Los intentos previos requieren revision manual."
}

$normalizedRows |
    Format-Table -Wrap -Property @(
        @{ Label = "Agente"; Expression = { $_.Name }; Width = 28 }
        @{ Label = "ID"; Expression = { $_.PackageId }; Width = 38 }
    ) | Out-String -Width 80 | Write-Host

$context = Assert-GraphPrerequisites
$powerPlatformAuthentication = $null
if ($Action -eq "Delete" -and -not $VerifyDeleteOnly -and $precheckRows.Count -gt 0) {
    $powerPlatformAuthentication = Get-PowerPlatformDelegatedToken -GraphContext $context
}

Write-Host ""
Write-Host "Cuenta: $($context.Account)"
Write-Host "Tenant: $($context.TenantId)"
Write-Host "Accion: $Action; agentes involucrados: $agentCount; modo: $operationMode"
Write-Host "Read API: $ReadApiVersion"
if ($Action -eq "Delete" -and -not $VerifyDeleteOnly) {
    Write-Host "Delete API: Power Platform api-version=1 (204); Graph se usa solo para lectura."
} else {
    Write-Host "Write API Graph: $WriteApiVersion"
}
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
    Account = ConvertTo-CleanString (Get-ObjectPropertyValue -InputObject $context -PropertyName "Account")
    InputHash = $inputHash
    ResumeReport = $ResumeReportPath
    ReportPath = $reportPath
    Results = [System.Collections.Generic.List[object]]::new()
    Platforms = @{}
    Environments = @{}
    Bots = @{}
    Identities = @{}
}

foreach ($row in $normalizedRows) {
    $audit.Platforms[$row.PackageId] = $row.Platform
    if (-not $VerifyDeleteOnly) {
        $audit.Environments[$row.PackageId] = $row.EnvironmentId
        $audit.Bots[$row.PackageId] = $row.BotId
        $audit.Identities[$row.PackageId] = $row.EntraAgentId
    }
    $planMessage = if ($VerifyDeleteOnly) {
        "Pendiente de corroborar ausencia del catalogo desde el reporte anterior. No se enviaran escrituras."
    }
    else {
        "Pendiente de prevalidacion."
    }
    Add-ActionResult -Audit $audit -PackageId $row.PackageId -CsvName $row.Name `
        -ActionName $Action -Phase "PLAN" -Result "PLANNED" -Message $planMessage
    $skipMessage = ""
    if ($resumeExcluded.Contains($row.PackageId)) {
        Add-ActionResult -Audit $audit -PackageId $row.PackageId -CsvName $row.Name `
            -ActionName $Action -Phase "PLAN" -Result "PREVIOUSLY_ATTEMPTED" `
            -Message "Se omite por intento previo registrado; revise el reporte de origen y el estado antes de cualquier nuevo cambio."
        continue
    }
    $skipResult = "SKIPPED_PLATFORM"
    if (-not $VerifyDeleteOnly -and (($Action -eq "Delete" -and (ConvertTo-CanonicalPlatform $row.Platform) -ne "Copilot Studio") -or
        ($Action -ne "Delete" -and -not (Test-SupportedPlatform $row.Platform)))) {
        $skipMessage = "Agente omitido: plataforma '$($row.Platform)' fuera del alcance de $Action. No se consultara ni modificara este paquete."
    }
    elseif (-not $VerifyDeleteOnly -and $Action -eq "Delete" -and $skipReasons.ContainsKey($row.PackageId)) {
        $skipMessage = $skipReasons[$row.PackageId]
        $skipResult = "SKIPPED_IDENTITY"
    }
    if ($skipMessage) {
        Add-ActionResult -Audit $audit -PackageId $row.PackageId -CsvName $row.Name `
            -ActionName $Action -Phase "PLAN" -Result $skipResult -Message $skipMessage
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
        $verificationFailed = $false
        for ($offset = 0; $offset -lt $plan.Count; $offset += $BatchSize) {
            if ($offset -gt 0 -and $BatchPauseSeconds -gt 0) {
                Start-Sleep -Seconds $BatchPauseSeconds
            }
            $last = [math]::Min($offset + $BatchSize, $plan.Count) - 1
            $verificationItems = @($plan.ToArray()[$offset..$last])
            if (-not (Wait-PackageDeletion -Items $verificationItems -Audit $audit)) {
                $verificationFailed = $true
            }
        }
        if ($verificationFailed) {
            throw "La verificacion de $agentCount agentes termino con estados sin confirmar. No se envio ningun DELETE. Revise $reportPath."
        }
        return
    }

    $precheckIndex = 0
    foreach ($row in $precheckRows) {
        $precheckIndex++
        if ($precheckIndex -gt 1 -and ($precheckIndex - 1) % $BatchSize -eq 0 -and $BatchPauseSeconds -gt 0) {
            Write-Host "Pausa entre bloques de prevalidacion: $BatchPauseSeconds segundos."
            Start-Sleep -Seconds $BatchPauseSeconds
        }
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

            if ($StopOnError -or $throttleState.Failure -or $serviceFailureState.Failure) {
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
        Write-Warning "Delete elimina permanentemente el agente y su identidad Entra asociada. El CSV vincula Title ID con Environment Id/Bot Id; Graph no verifica esa vinculacion. Valide independientemente cada destino."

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
        if ($attemptedIds.Count -gt 1 -and ($attemptedIds.Count - 1) % $BatchSize -eq 0 -and $BatchPauseSeconds -gt 0) {
            Write-Host "Pausa entre bloques de ejecucion: $BatchPauseSeconds segundos."
            Start-Sleep -Seconds $BatchPauseSeconds
        }
        $eventParameters = @{
            Audit = $audit
            PackageId = $row.PackageId
            CsvName = $row.Name
            GraphName = $item.GraphName
            PreviousStatus = $item.GraphStatus
            ActionName = $Action
        }
        $target = "Agente $($attemptedIds.Count) de $($plan.Count); Tenant=$TenantId; $($item.GraphName) [$($row.PackageId)]"
        if ($Action -eq "Delete") { $target += "; Environment=$($row.EnvironmentId); Bot=$($row.BotId)" }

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

            $writeUri = "https://graph.microsoft.com/$WriteApiVersion/copilot/admin/catalog/packages/$([uri]::EscapeDataString($row.PackageId))/$($Action.ToLowerInvariant())"
            $method = if ($Action -eq "Delete") { "DELETE Power Platform api-version=1" } else { "POST Graph" }

            Add-ActionResult @eventParameters -Phase "EXECUTE" -Result "INTENT" `
                -Message "Se intentara $method. Si no hay resultado posterior, el desenlace es desconocido; verifique antes de reejecutar."

            try {
                $response = if ($Action -eq "Delete") {
                    Invoke-PowerPlatformDelete -Row $row -Authentication $powerPlatformAuthentication
                } else {
                    Invoke-PackageRequest -Method POST -Uri $writeUri
                }
                $diagnostics = Get-RequestDiagnostics -Response $response
                $acceptedMessage = if ($Action -eq "Delete") {
                    "Power Platform devolvio HTTP 204, exito segun la guia version 1. No se realiza verificacion posterior independiente."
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

                if ($null -ne $statusCode -and $statusCode -ge 400 -and $statusCode -lt 500 -and $statusCode -ne 408) {
                    throw
                }

                $diagnostics = Get-RequestDiagnostics -ErrorRecord $_
                if ($Action -eq "Delete") {
                    Add-ActionResult @eventParameters @diagnostics -Phase "EXECUTE" -Result "REQUEST_UNCERTAIN" `
                        -Message "Desenlace de DELETE desconocido. HTTP 504 puede continuar en segundo plano; 200 no confirma el contrato version 1. No se repetira ni verificara automaticamente. Compruebe el agente en Power Platform antes de reejecutar. Detalle: $($_.Exception.Message)"
                    $executionFailed = $true
                    Write-Warning "Resultado de DELETE incierto para '$($row.PackageId)'. No se reenviara ni se consultara el estado automaticamente."
                    if ($StopOnError -or $throttleState.Failure -or $serviceFailureState.Failure) {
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

                if ($StopOnError -or $throttleState.Failure -or $serviceFailureState.Failure) {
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

            if ($StopOnError -or $throttleState.Failure -or $serviceFailureState.Failure) {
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
            Write-Host "Delete: HTTP 204 es exito segun la guia; ACCEPTED no es verificacion independiente. REQUEST_UNCERTAIN exige comprobar Power Platform; Graph no prueba eliminacion."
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
    if ($Action -in @("Validate", "Block")) {
        Show-ExecutionSummary -ActionName $Action -LastResults $lastResults
    }
    if (-not $VerifyDeleteOnly -and $Action -in @("Validate", "Block", "Delete")) {
        Export-ActionInventories -Inventory $rows -NormalizedRows @($normalizedRows) -Audit $audit
    }
}