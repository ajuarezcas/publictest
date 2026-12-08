#requires -Version 7.2
#requires -Modules Microsoft.Graph.Authentication

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($null -eq ("Agent365SdkOfflineHandler" -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class Agent365SdkOfflineHandler : HttpMessageHandler
{
    public string ObservedUri { get; private set; }
    public int Calls { get; private set; }

    protected override Task<HttpResponseMessage> SendAsync(
        HttpRequestMessage request, CancellationToken cancellationToken)
    {
        ObservedUri = request.RequestUri.AbsoluteUri;
        Calls++;
        var response = new HttpResponseMessage(
            request.Method == HttpMethod.Get ? HttpStatusCode.OK : HttpStatusCode.NoContent);
        response.RequestMessage = request;
        if (request.Method == HttpMethod.Get)
        {
            response.Content = new StringContent(
                "{\"id\":\"T_test-1\"}", Encoding.UTF8, "application/json");
        }
        return Task.FromResult(response);
    }
}
'@
}

$scriptPath = Join-Path (Split-Path $PSScriptRoot -Parent) "Invoke-Agent365FilteredAction.ps1"
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)

if ($parseErrors.Count -gt 0) {
    throw "El script contiene errores de sintaxis."
}

$functionNames = @("Get-ObjectPropertyValue", "ConvertTo-CleanString", "Invoke-PackageRequest")
$definitions = $ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -in $functionNames
}, $false)

foreach ($definition in $definitions) {
    . ([scriptblock]::Create($definition.Extent.Text))
}

$types = [AppDomain]::CurrentDomain.GetAssemblies() |
    Where-Object { $_.GetName().Name -like "Microsoft.Graph*Authentication*" } |
    ForEach-Object { $_.GetExportedTypes() }
$sessionType = $types | Where-Object Name -eq "GraphSession" | Select-Object -First 1
$authType = $types | Where-Object Name -eq "AuthContext" | Select-Object -First 1
$session = $sessionType.GetProperty("Instance").GetValue($null)
$previousContext = $session.AuthContext
$previousEnvironment = $session.Environment
$previousClient = $session.GraphHttpClient
$requestContext = Get-MgRequestContext
$previousRetry = $requestContext.MaxRetry
$previousTimeout = [int]$requestContext.ClientTimeout.TotalSeconds
$TenantId = [guid]"11111111-1111-1111-1111-111111111111"
$graphAuthenticationState = @{ Failure = $null }
$handler = [Agent365SdkOfflineHandler]::new()
$client = [System.Net.Http.HttpClient]::new($handler)
$client.BaseAddress = [uri]"https://graph.microsoft.com/v1.0/"

try {
    $context = [Activator]::CreateInstance($authType)
    $context.Environment = "Global"
    $context.TenantId = $TenantId.ToString()
    $context.PSHostVersion = $PSVersionTable.PSVersion
    $session.AuthContext = $context
    $session.Environment = Get-MgEnvironment -Name Global
    $aadEndpoint = $session.Environment.AzureADEndpoint
    Microsoft.Graph.Authentication\Set-MgRequestContext `
        -MaxRetry 0 -ClientTimeout 60 -WhatIf:$false -Confirm:$false | Out-Null
    $session.GraphHttpClient = $client

    foreach ($method in @("GET", "POST")) {
        $uri = "https://graph.microsoft.com/v1.0/copilot/admin/catalog/packages/T_test-1"

        if ($method -eq "POST") {
            $uri = "https://graph.microsoft.com/beta/copilot/admin/catalog/packages/T_test-1/block"
        }

        $response = Invoke-PackageRequest -Method $method -Uri $uri
        $expectedStatus = if ($method -eq "GET") { 200 } else { 204 }

        if (
            $response.HttpStatus -ne $expectedStatus -or
            $handler.ObservedUri -cne $uri -or
            $session.Environment.Name -ne "Global" -or
            $session.Environment.AzureADEndpoint -cne $aadEndpoint
        ) {
            throw "La solicitud $method altero el entorno del SDK o construyo una URI incorrecta."
        }

        $currentSettings = Get-MgRequestContext

        if (
            $currentSettings.MaxRetry -ne 0 -or
            $currentSettings.ClientTimeout.TotalSeconds -ne 60 -or
            -not [object]::ReferenceEquals($session.GraphHttpClient, $client)
        ) {
            throw "La solicitud cambio las opciones HTTP o descarto el cliente del SDK."
        }

        Write-Output "PASS: SDK real $method, URI correcta, entorno Global y mismo cliente HTTP."
    }

    foreach ($invalidUri in @("not-a-uri", "http://graph.microsoft.com/v1.0/copilot/admin/catalog/packages/T_test-1", "https://example.invalid/v1.0/copilot/admin/catalog/packages/T_test-1")) {
        $rejected = $false

        try {
            $null = Invoke-PackageRequest -Method GET -Uri $invalidUri
        }
        catch {
            $rejected = $_.Exception.Message -like "URI de paquete no permitida:*"
        }

        if (-not $rejected -or $handler.Calls -ne 2) {
            throw "Una URI invalida alcanzo el transporte HTTP."
        }
    }

    Write-Output "PASS: URI invalida, HTTP sin TLS y host externo rechazados antes del transporte."
}
finally {
    Microsoft.Graph.Authentication\Set-MgRequestContext `
        -MaxRetry $previousRetry -ClientTimeout $previousTimeout -WhatIf:$false -Confirm:$false |
        Out-Null
    $session.AuthContext = $previousContext
    $session.Environment = $previousEnvironment
    $session.GraphHttpClient = $previousClient
    $client.Dispose()
}

Write-Output "Pruebas del SDK completadas con transporte en memoria, sin red, credenciales ni autenticacion real."
