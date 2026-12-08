# Administracion de agentes de Agent 365 desde CSV

[Invoke-Agent365FilteredAction.ps1](./Invoke-Agent365FilteredAction.ps1) permite validar, bloquear, desbloquear o eliminar paquetes de agentes mediante Microsoft Graph, usando un CSV exportado desde **Microsoft 365 admin center > Agents > Registry**.

> **Este es un script de prueba, no una solucion certificada para produccion.** Se proporciona tal cual, sin garantias de funcionamiento o idoneidad para un entorno especifico. Debe probarse y validarse en un entorno controlado de no produccion antes de implementarlo o ejecutarlo en produccion.

## Matriz de operaciones por plataforma

> [!IMPORTANT]
> Esta tabla describe **lo que permite el script**, no una certificacion de compatibilidad de Microsoft Graph por plataforma. Una operacion habilitada puede ser rechazada por el servicio o no mantenerse aplicada.

| Plataforma del agente | `Validate` | `Block` | `Unblock` | `Delete` | `Delete -VerifyDeleteOnly` |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Copilot Studio** | Lectura | Habilitado | Habilitado | **Experimental** | Lectura |
| **Microsoft 365 Copilot Agent Builder** | Lectura | Habilitado | Habilitado | **Experimental** | Lectura |
| **Microsoft Foundry / Foundry** | **Lectura + RBAC** | Habilitado | **No soportado en el script** | **Experimental + RBAC** | Lectura |
| **SharePoint** | Lectura | Habilitado | Habilitado | **Omitido** | Lectura |
| **Otras plataformas no vacias** | Lectura | Habilitado | Habilitado | **Omitido** | Lectura |

**Como interpretar la tabla**

- **Lectura:** consulta y comprueba los datos, sin modificar agentes. `VerifyDeleteOnly` usa un reporte anterior con evidencia de intento de eliminacion, no el CSV de agentes.
- **RBAC:** para Foundry, `Validate` y `Delete` exigen comprobar **Foundry Owner** activo sobre la cuenta o proyecto correspondiente, directamente o por herencia/grupos. Si falta el rol o no puede comprobarse, el lote no inicia cambios. Tambien aplica a `Delete -WhatIf`; `VerifyDeleteOnly` no requiere este control.
- **Habilitado:** el script permite intentar la operacion, sujeto a identidad, permisos, confirmaciones y respuesta de Graph. No garantiza soporte del servicio para todas las plataformas.
- **Experimental:** `Delete` solo se intenta para Studio, Builder y Foundry; su ruta no figura en el indice publico actual consultado. No se garantiza disponibilidad ni soporte oficial para ninguna de esas plataformas.
- **Omitido / no soportado en el script:** registra `SKIPPED_PLATFORM`, sin consultar ni modificar ese paquete. Tambien aplica a `-WhatIf`; los demas agentes elegibles siguen procesandose.
- **Alias:** `Agent Builder in Microsoft 365 Copilot` equivale a `Microsoft 365 Copilot Agent Builder`; `Microsoft Foundry` equivale a `Foundry`.

> [!WARNING]
> **Unblock de Foundry no esta soportado por este script.** En las ejecuciones observadas, Graph acepto el POST con HTTP 204 y devolvio temporalmente `Unblocked`, pero consultas posteriores en **v1.0 y beta** volvieron a mostrar `Blocked`. Por eso se omite la operacion para Foundry y no se declara un desbloqueo confirmado.
>
> Esto **no demuestra que la API prohiba Unblock para Foundry**: no hay una restriccion oficial por plataforma verificada. Gestiona estos agentes desde el portal y comprueba que el estado persista; el portal tampoco garantiza que no se vuelvan a bloquear.

## Flujo recomendado

1. Revisa los [requisitos](#requisitos) y el CSV; conserva exclusivamente los agentes que quieres administrar.
2. Identifica el GUID del tenant correcto y proporciona ese GUID mediante `-TenantId` en cada ejecucion.
3. Ejecuta `Validate` y revisa todos los resultados antes de continuar.
4. Simula la accion elegida con `-WhatIf`, por ejemplo `Block -WhatIf` o `Delete -ConfirmDelete -WhatIf`, y revisa el plan y el reporte.
5. Ejecuta la accion real solo despues de revisar la simulacion. Para Block/Unblock, comprueba `CONFIRMED` o `NO_CHANGE`. Para Delete, `ACCEPTED` solo indica que Graph acepto la solicitud: no hay verificacion posterior automatica. Comprueba el estado en el servicio antes de repetir una eliminacion.
6. Evalua `Delete` solo en un entorno de prueba y tras comprobar su disponibilidad. No requiere bloquear previamente el agente. No reejecutes operaciones con desenlace incierto sin investigar.

Para empezar, desde la carpeta donde guardaste el script y el export:

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Validate
```

Sustituye el GUID y el nombre del CSV por los reales. Continua con los [ejemplos de ejecucion](#ejemplos-de-ejecucion) solamente despues de revisar el resultado de cada paso.

## Aviso: script de prueba

- Valida los permisos, el tenant, los identificadores del CSV y los resultados de cada accion con agentes de prueba.
- Ejecuta primero `Validate` y las simulaciones con `-WhatIf`. Una simulacion no sustituye las pruebas reales en un entorno de no produccion.
- El bloqueo, desbloqueo y la eliminacion pueden afectar la disponibilidad de los agentes. El script no incluye rollback automatico.
- Antes de usarlo en produccion, obten las aprobaciones de cambio correspondientes y define un plan de recuperacion acorde con tu entorno. La evaluacion del riesgo y la autorizacion de uso corresponden a quien lo implementa.

El CSV determina el alcance completo de la operacion. El script no descubre agentes adicionales. Antes de iniciar cambios, todos los paquetes deben superar una prevalidacion de identidad y estado contra Graph.

> La eliminacion afecta al paquete del catalogo. El script no elimina la identidad de Entra ni utiliza `Entra agent ID` como identificador del paquete.

## Carpetas y ejecucion portable

No necesitas reproducir la estructura de este repositorio: puedes copiar solamente el script y proporcionar la ruta de un CSV existente.

- De forma predeterminada, los reportes se guardan en **`Results` junto al script**, aunque lo ejecutes desde otra ubicacion.
- Tras validar el CSV y los prerrequisitos, el script crea automaticamente la carpeta de reportes y sus directorios padres faltantes. Esto tambien ocurre con `-WhatIf`, porque el reporte es evidencia local de la simulacion.
- Puedes cambiar la salida con `-ReportFolder 'C:\Reportes\Agent365\Ejecuciones'`; las carpetas faltantes de esa ruta tambien se crean.
- Si proporcionas una ruta relativa mediante `-ReportFolder`, se interpreta respecto de la ubicacion actual de PowerShell.
- Si faltan permisos o alguna parte de la ruta es un archivo en lugar de una carpeta, el script se detiene antes de consultar o modificar paquetes.
- No crea ni sustituye el CSV de entrada, no instala modulos y no necesita la carpeta de pruebas para funcionar.

Ejemplo desde cualquier ubicacion de PowerShell:

```powershell
& 'C:\Herramientas\Agent365\Invoke-Agent365FilteredAction.ps1' `
    -CsvPath 'C:\Datos\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Validate
```

En este ejemplo, se crea `C:\Herramientas\Agent365\Results` si no existe.

## Requisitos

- PowerShell **7.2 o superior** (`pwsh`). Windows PowerShell 5.1 no es compatible.
  - [Descargar PowerShell 7 (última versión estable para Windows)](https://github.com/PowerShell/PowerShell/releases/latest). En la página de la versión, descarga el instalador de Windows correspondiente a la arquitectura de tu equipo; consulta las [instrucciones oficiales de instalación](https://learn.microsoft.com/powershell/scripting/install/install-powershell-on-windows?view=powershell-7.6) si necesitas ayuda.
- Modulo `Microsoft.Graph.Authentication` con soporte de `HttpResponseMessage`, `SkipHttpErrorCheck`, `Get-MgRequestContext` y `Set-MgRequestContext`.
- Conectividad con Microsoft Graph.
- Licencia de Microsoft Agent 365, requerida por la API.
- El GUID del tenant esperado, obligatorio mediante `-TenantId`.
- Para `Validate` y `Delete -VerifyDeleteOnly`: `CopilotPackages.Read.All` o `CopilotPackages.ReadWrite.All`, con el consentimiento correspondiente.
- Para cambiar agentes: una sesion **Delegated**, una cuenta autorizada y `CopilotPackages.ReadWrite.All`. El script no admite escrituras con una sesion de aplicacion.
- Para eliminar Foundry: **Foundry Owner**, antes **Azure AI Owner**, activo sobre el proyecto o cuenta correspondiente, o heredado de un ambito padre. Es un requisito de seguridad **del script**, no un requisito universal verificado del endpoint DELETE de Graph.
- Si el CSV incluye Foundry y ejecutas `Validate` o `Delete`, incluso con `-WhatIf`: **Azure CLI (`az`) con soporte de `az login --skip-subscription-discovery`**, AzureCloud, Graph **Delegated** y `Foundry resource Id` valido en cada fila Foundry. Se reutiliza la sesion Azure con la **misma cuenta y tenant que Graph**; si hace falta autenticar o alinear la cuenta/tenant, se solicita un unico inicio de sesion por ejecucion, sin enumerar ni seleccionar suscripciones. Azure CLI debe poder consultar el usuario autenticado, su pertenencia transitiva a grupos y las asignaciones RBAC del ambito ARM. No se necesita `Az.Resources`.
- Permisos para crear o escribir en la ruta de reportes, incluso con `-WhatIf`. No es necesario crear previamente las carpetas.
- Un export CSV con los identificadores reales de los paquetes.

Si el modulo no esta instalado:

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
```

Los siguientes ejemplos suponen que la ubicacion actual es la carpeta que contiene el script y que el export se llama `agentes.csv`. Sustituye ese nombre por el de tu archivo.

### Validacion automatica de prerrequisitos

El script valida primero el CSV localmente. Antes de consultar paquetes:

1. Comprueba que `Microsoft.Graph.Authentication` este disponible y pueda importarse.
2. Verifica los comandos y parametros de autenticacion, solicitudes HTTP y configuracion de reintentos.
3. Reutiliza la sesion de Graph o solicita autenticacion en el tenant indicado si no existe, con el permiso correspondiente a la accion.
4. Exige que el tenant de la sesion coincida con `-TenantId`, que el entorno sea `Global` y que `Scopes` incluya el permiso requerido.
5. Comprueba el tipo de autenticacion antes de las escrituras.
6. Crea un reporte unico y persiste el plan antes de enviar solicitudes a los paquetes.

Si una comprobacion falla, muestra el motivo y no inicia cambios. No instala ni actualiza modulos automaticamente. PowerShell 7.2 o superior sigue siendo obligatorio mediante `#requires`.

La conectividad y el acceso de lectura se comprueban con las consultas autenticadas de prevalidacion, sin descargar `$metadata`. Tambien se realizan con `-WhatIf`. Antes de cada solicitud se comprueba que la sesion siga en el tenant y entorno esperados.

Estas comprobaciones no certifican la licencia, los roles administrativos de Microsoft 365 ni la disponibilidad de los endpoints: Graph evalua cada solicitud. El control especifico de Foundry verifica asignaciones RBAC, no la autorizacion efectiva de una futura eliminacion. Debes verificar que el GUID que proporcionas corresponda al tenant que deseas administrar.

### RBAC estricto para Foundry

> [!IMPORTANT]
> **Foundry Owner es obligatorio para eliminar Foundry con este script.** `Validate` verifica este prerrequisito sin eliminar ni modificar agentes. `Delete` lo verifica en la prevalidacion del lote y nuevamente antes de cada escritura Foundry, para detectar revocaciones posteriores.

El rol se identifica por su **ID oficial `c883944f-8b7b-4483-af10-35834be79c4a`**, no por el nombre mostrado. Se reconoce asi el mismo rol aunque Azure todavia lo llame **Azure AI Owner**. Consulta la [documentacion oficial de RBAC de Foundry](https://learn.microsoft.com/en-us/azure/foundry/concepts/rbac-foundry).

- El ambito se obtiene del ARM ID de `Foundry resource Id`. Si termina en `/projects/<proyecto>/agents/<agente>`, se comprueba el **proyecto padre**, no el agente: el ambito de agente solo se evalua para acceso a su endpoint, no para gestionar el proyecto. Tambien se admiten IDs de cuenta o proyecto.
- Se consultan las asignaciones mediante **GET directo a ARM**, con API `2022-04-01` y filtro `atScope() and assignedTo('<ID-del-usuario>')`, incluyendo **grupos transitivos y ambitos padres**. Se exige el rol sobre el ambito objetivo o un ancestro, no sobre un recurso diferente ni solo sobre un agente. Se recorren todas las paginas y se valida su endpoint, ambito y filtro antes de consultar cada enlace.
- Un rol **PIM elegible pero no activado** no satisface el requisito. Activalo antes de ejecutar el script. Las asignaciones con condiciones no evaluadas se rechazan; no se sustituyen por roles `Owner`, `Contributor`, `Foundry Account Owner` o roles personalizados.
- Si falta Azure CLI, la sesion no coincide, falla la consulta o no hay una asignacion verificable, se registra `PRECHECK / ERROR` y **no se inicia ninguna escritura del lote**, aunque otros agentes pasen su prevalidacion. Un ARM ID ausente o mal formado se rechaza localmente antes de autenticar.
- Cada comprobacion satisfactoria registra **`RBAC_OK`**, con ID de rol, usuario y ambitos, en el CSV de resultados. No sustituye la validacion de identidad y estado del paquete.
- Si el rol se revoca antes de una escritura, ese `Delete` no se envia y se registra el error. Los cambios anteriores no se revierten; `-StopOnError` conserva su comportamiento para detener tambien las siguientes operaciones.
- La autenticacion Azure valida se reutiliza entre comprobaciones. Si falta, requiere renovacion o no coincide con la cuenta/tenant de Graph, se permite **un unico `az login --tenant ... --skip-subscription-discovery`** por ejecucion. Usa credenciales Azure disponibles o solicita interaccion/MFA si es necesario. Se vuelve a comprobar la identidad: si no coincide, se detiene la prevalidacion. Una cancelacion no genera mas ventanas por agente.
- **No selecciona una suscripcion:** no utiliza `--subscription`, no ejecuta `az account set` ni descubre el catalogo de suscripciones al autenticar. Una sesion de tenant sin suscripcion activa tambien es admisible. No utiliza `az role assignment list` ni `az rest` para el GET, porque pueden buscar la suscripcion del URL en el perfil. El token se obtiene con `az account get-access-token --tenant ... --resource https://management.azure.com/`; PowerShell consulta directamente el recurso del CSV, cuyo ARM ID necesariamente contiene una suscripcion. Eso no cambia ni requiere esa suscripcion en el perfil.
- **Graph y Azure no comparten el mismo token:** sus audiencias son diferentes. Se reutiliza la autenticacion Azure para la misma identidad de Graph, no el bearer token de Graph contra ARM. No se asignan roles ni se agregan permisos Graph. La comprobacion de asignaciones **no certifica** ausencia de denegaciones, propagacion de permisos, autorizacion de Graph ni eliminacion del recurso de origen.
- El token ARM permanece **en memoria**, sin escribirlo en reportes ni pasarlo por la linea de comandos. Los GET tienen timeout de 60 segundos y no siguen redirecciones. Un HTTP 403/404 de ARM se informa con su causa y no activa login ni seleccion de suscripcion: verifica el ARM ID y `Microsoft.Authorization/roleAssignments/read`. Consulta la [API oficial para listar asignaciones RBAC](https://learn.microsoft.com/en-us/azure/role-based-access-control/role-assignments-list-rest).

Puedes preparar la sesion Azure manualmente, aunque el script tambien la solicita cuando hace falta. Usa la misma cuenta que Graph, sin seleccionar suscripciones:

```powershell
az login --tenant '<GUID-del-tenant>' --skip-subscription-discovery

.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Validate
```

El script no exige que la suscripcion activa de Azure CLI coincida con la del CSV. `Block`, `Unblock` y `Delete -VerifyDeleteOnly` no realizan esta validacion RBAC ni necesitan Azure CLI. Consulta la [autenticacion Azure sin descubrimiento de suscripciones](https://techcommunity.microsoft.com/blog/azuretoolsblog/faster-az-login-introducing---skip-subscription-discovery-and-targeted---subscri/4526116).

## Formato y validaciones del CSV

El archivo debe estar delimitado por comas e incluir estas columnas:

| Columna | Uso |
| --- | --- |
| `Title ID` | Identificador del paquete utilizado en las solicitudes a Graph. |
| `Name` | Nombre que se compara con el devuelto por Graph. |
| `Status` | Estado del export; se muestra como informacion, no filtra acciones. |
| `Publisher` | Columna requerida; su valor no se usa como filtro. |
| `Publisher Type` | Informativo; no se restringe a `LOB`. La columna sigue siendo requerida. |
| `Platform` | Valor no vacio; se admiten distintas plataformas y lotes mixtos. Debe coincidir con Graph. |
| `Entra agent ID` | Dato auxiliar; no se usa como identificador de las solicitudes. Se compara cuando Graph tambien devuelve `agentIdentityId`. |
| `Foundry resource Id` | Requerida solo para filas Foundry en `Validate` y `Delete`. ARM ID de cuenta, proyecto o agente; determina el ambito Azure para comprobar Foundry Owner. No reemplaza `Title ID`. |

Ejemplo con identificadores ficticios, no aptos para ejecutar operaciones reales:

```csv
Title ID,Name,Status,Publisher,Publisher Type,Platform,Entra agent ID
T_ejemplo-001,Agente Demo Uno,Available,Contoso,LOB,Copilot Studio,
T_ejemplo-002,Agente Demo Dos,Available,Contoso,LOB,Copilot Studio,
```

Controles aplicados antes de procesar los agentes:

- El CSV debe contener registros y todas las columnas requeridas.
- Los `Title ID` no pueden estar vacios ni duplicados y deben cumplir `^T_[A-Za-z0-9-]+$`.
- Se eliminan espacios al inicio y al final de los valores; `T\_` se normaliza a `T_`.
- Se rechaza todo el archivo si alguna fila tiene una plataforma vacia. No hay una lista cerrada de tipos de publicador o plataformas permitidos.
- Durante la validacion local inicial, antes de autenticar y tambien con `-Action Validate`, se advierte si el CSV contiene plataformas distintas de Copilot Studio, Agent Builder o Foundry, reconociendo sus nombres equivalentes. La advertencia indica cantidad de agentes y plataformas fuera del alcance de soporte declarado para eliminacion. No cambia `Validate` ni `Block`. En `Delete`, incluso con `-WhatIf`, esos agentes se omiten antes de consultar Graph y quedan registrados como `SKIPPED_PLATFORM`, sin cancelar los agentes elegibles. `Unblock` omite especificamente Foundry, como se explica en su ejemplo. Las omisiones son politicas del script, no prohibiciones de Graph ni certificaciones de soporte oficial para otras plataformas. No se aplican a `-VerifyDeleteOnly`, que puede comprobar eliminaciones anteriores de cualquier plataforma sin enviar escrituras.
- Se rechazan nombres vacios.
- Se consultan todos los paquetes antes de modificar cualquiera. Un error de prevalidacion cancela las escrituras del lote completo.
- Graph debe devolver el mismo `id`, un nombre no vacio, un `type` no vacio, una plataforma no vacia que coincida con el CSV y un `isBlocked` booleano. No se restringen los tipos a `lob` o `custom`, ni las plataformas a `Copilot Studio`, ni se asume una equivalencia con `Publisher Type` del CSV. Se admiten lotes con distintas plataformas. Aceptar un tipo o plataforma no garantiza que Graph admita todas las acciones para ese paquete; los rechazos del servicio se registran como errores. El alcance sigue siendo los paquetes expuestos por esta API, no todos los recursos de sus plataformas de origen.
- El nombre debe coincidir con `Name`, incluyendo mayusculas y minusculas, salvo que se indique `-SkipNameValidation`. Este parametro nunca permite un nombre ausente en Graph.
- Se compara tambien `publisher` si el CSV proporciona ese valor.
- Si el CSV proporciona `Entra agent ID` y Graph devuelve `agentIdentityId`, deben coincidir. Una diferencia real cancela la prevalidacion del lote, incluso con `-SkipNameValidation`.
- Si Graph omite `agentIdentityId` o lo devuelve nulo o vacio, el dato Entra se trata como informativo: se advierte que no pudo corroborarse y se permite continuar si pasan todos los demas controles. `Validate` devuelve `VALID_WITH_WARNINGS`; las escrituras conservan la advertencia en el reporte. No se afirma que la identidad Entra haya sido verificada.
- `Delete` no requiere bloqueo previo: se admiten paquetes bloqueados o no bloqueados, tanto en simulacion como en ejecucion real. Se mantienen los controles previos y las confirmaciones, pero no hay verificacion posterior automatica. El script nunca bloquea automaticamente un paquete para eliminarlo.

Para comparar plataformas, se reconocen explicitamente estas equivalencias, en ambos sentidos:

- `Agent Builder in Microsoft 365 Copilot` (export del portal) y `Microsoft 365 Copilot Agent Builder` (Graph).
- `Microsoft Foundry` (export del portal) y `Foundry` (Graph).

Se conservan los valores originales del CSV y los mensajes; las equivalencias se aplican en prevalidacion, relectura y verificacion posterior.

No se convierten otras plataformas o tipos desconocidos en valores supuestamente equivalentes, ni se utilizan coincidencias aproximadas. Si Graph devuelve una plataforma distinta de la indicada en esa fila del CSV, salvo las equivalencias anteriores, un identificador diferente o un contrato incompleto, el script se detiene sin iniciar cambios; revisa el export y el contrato del servicio.

## Autenticacion y tenant de destino

Cada ejecucion exige `-TenantId '<GUID-del-tenant>'`. Si deseas autenticarte previamente para validar:

```powershell
Connect-MgGraph `
    -TenantId '<GUID-del-tenant>' `
    -Environment Global `
    -Scopes 'CopilotPackages.Read.All' `
    -NoWelcome

Get-MgContext | Select-Object Account, TenantId, Scopes
```

Para `Block`, `Unblock` o `Delete` con escrituras, conecta con `CopilotPackages.ReadWrite.All`. `Delete -VerifyDeleteOnly` solo requiere lectura. Si ya existe una sesion de otro tenant o con permisos insuficientes, el script se detiene: **no cambia automaticamente de tenant ni agrega permisos a una sesion existente**. Revisa la cuenta y vuelve a autenticarte explicitamente cuando corresponda.

### Autenticacion repetida o cancelada

`InteractiveBrowserCredential authentication failed: User canceled authentication` significa que el SDK necesito iniciar sesion o renovar la autenticacion y el proceso interactivo se cancelo. Tener un contexto en `Get-MgContext` no demuestra que su token siga siendo utilizable. La captura por si sola no permite distinguir entre una sesion revocada, problemas del navegador o requisitos de MFA/acceso condicional.

En Microsoft.Graph.Authentication 2.41.2 se comprobo que `Set-MgRequestContext` descarta el cliente HTTP, incluso cuando se asignan los mismos valores. Reconfigurarlo antes y despues de cada consulta recreaba el cliente y su proveedor de autenticacion, favoreciendo solicitudes repetidas de seleccion de cuenta. El script ahora configura reintentos SDK en cero y timeout de 60 segundos una sola vez para todo el lote, reutiliza el cliente entre consultas y escrituras, y restaura los valores originales al terminar, incluso ante errores. Si las opciones ya son las necesarias o todos los agentes se omiten, no las cambia. Esto no evita un inicio de sesion legitimo cuando no hay credenciales utilizables ni elimina MFA.

Despues del primer error de autenticacion del SDK o HTTP 401, el script suspende las solicitudes a Graph durante el resto de esa ejecucion. Los agentes pendientes registran errores o verificaciones sin confirmar, sin repetir ventanas de autenticacion por cada agente. No reintenta escrituras ni cambia de cuenta automaticamente. Una nueva ejecucion permite volver a intentarlo despues de reparar la sesion.

Si el navegador falla, restablece la sesion explicitamente con codigo de dispositivo:

```powershell
Disconnect-MgGraph
Connect-MgGraph `
    -TenantId '<GUID-del-tenant>' `
    -Environment Global `
    -Scopes 'CopilotPackages.ReadWrite.All' `
    -ContextScope CurrentUser `
    -UseDeviceCode `
    -NoWelcome
```

Completa el inicio de sesion con el codigo que muestra el SDK. Para solo lectura, puedes usar `CopilotPackages.Read.All`. `CurrentUser` es el alcance persistente predeterminado del SDK; permite reutilizar su cache protegida y no es una garantia de que nunca vuelva a pedir autenticacion. No ejecutes `Disconnect-MgGraph` habitualmente: borra la sesion almacenada. MFA, acceso condicional y las restricciones del flujo de dispositivo siguen aplicandose y no deben deshabilitarse para evitar las solicitudes. Si ya hubo escrituras, revisa el reporte y su estado antes de repetirlas; para Delete puedes usar `-VerifyDeleteOnly`.

## Ejemplos de ejecucion

### 1. Validar sin modificar agentes

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Validate
```

Consulta los paquetes y verifica los nombres. No envia solicitudes de bloqueo, desbloqueo ni eliminacion.

**No necesitas ejecutar `Connect-MgGraph` previamente:** si `Get-MgContext` no devuelve una sesion, `Validate` solicita autenticacion automaticamente en el tenant de `-TenantId`, con `CopilotPackages.Read.All` y contexto persistente `CurrentUser`. Completa el inicio de sesion y MFA si se requieren; despues continua la validacion. Si ya existe una sesion valida, la reutiliza. Una sesion Graph de otro tenant o con permisos insuficientes sigue provocando un error, sin cambiarla automaticamente. Para Foundry se reutiliza o solicita separadamente la autenticacion Azure sin seleccionar suscripciones; no se certifica que un token existente siga vigente.

**No siempre aparecera una ventana:** con una sesion existente, la consola informa `Sesion de Graph existente validada: se reutiliza sin forzar autenticacion interactiva.` Incluso al llamar a `Connect-MgGraph`, el SDK puede reutilizar credenciales guardadas y solicitar interaccion solo si la necesita. Una consulta Graph con HTTP 200 confirma que esa solicitud ya se autentico; no demuestra que Azure CLI este conectada ni que el RBAC de Foundry sea suficiente.

La validacion de Foundry ya no busca la suscripcion del CSV en el perfil Azure CLI. Reutiliza la cuenta/tenant y consulta directamente el ambito ARM. Si es necesario reparar manualmente la sesion, puedes hacerlo sin seleccionar suscripciones:

```powershell
az login --tenant '<GUID-del-tenant>' --skip-subscription-discovery
az account show
```

Si falla la consulta RBAC, revisa el ARM ID, el tenant y los permisos de acceso. Volver a autenticar Graph no concede acceso Azure ni Foundry Owner; el script puede solicitar autenticacion Azure pero nunca asigna roles automaticamente.

Al finalizar `Validate`, incluso si falla la prevalidacion, muestra una **matriz compacta de operaciones** para Agent Builder, Copilot Studio y Foundry:

- **Lectura / Lectura + RBAC:** permiso OAuth de lectura detectado; para Foundry, tambien Foundry Owner comprobado en todos los ambitos de las filas Foundry del CSV.
- **Intentable:** detecta `CopilotPackages.ReadWrite.All` y autenticacion `Delegated`; para Delete de Foundry exige ademas RBAC verificado para todas esas filas. **No significa autorizado por el servicio**.
- **Sin RW / Delegated req:** falta el permiso OAuth de escritura o el tipo de sesion requerido.
- **RBAC pendiente:** Foundry Owner no pudo verificarse para todos los agentes Foundry del CSV, o no habia filas Foundry para comprobarlo. Se muestra el contador de agentes verificados; no se extrapola el rol a todo el tenant.
- **Omitido:** operacion excluida por la politica del script, como Unblock de Foundry.

`Get-MgContext` expone **scopes OAuth, no roles RBAC de Microsoft 365**: la consola indica que estos roles no estan verificados. Solo el RBAC Azure de Foundry utiliza la comprobacion existente con Azure CLI. La matriz reutiliza la sesion y los resultados de prevalidacion, **sin consultas adicionales, autenticaciones ni cambios de permisos**. No habilita operaciones ni evita los controles posteriores; si el lote tiene errores, no deben ejecutarse cambios. Delete conserva su caracter experimental.

### 2. Simular el bloqueo

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Block `
    -WhatIf
```

`-WhatIf` evita las mutaciones de agentes, pero realiza consultas a Graph y **crea y escribe el reporte incremental**. No prueba la autorizacion efectiva de escritura ni garantiza que una futura solicitud vaya a ser aceptada.

### 3. Bloquear realmente

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Block `
    -StopOnError
```

Tras validar todo el lote, se muestran los nombres, identificadores y estados obtenidos de Graph. PowerShell solicita confirmacion por tratarse de una operacion de impacto alto.

Antes de cada escritura, el paquete se consulta nuevamente. Se rechazan cambios de nombre y de `version` o `lastModifiedDateTime` cuando esas propiedades estaban presentes en la prevalidacion. Si el estado solicitado ya existe, no se envia la escritura.

### 4. Desbloquear

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Unblock
```

Agrega `-WhatIf` para simular antes de ejecutar la operacion real.

**Unblock de Foundry: no soportado por este script.** Se omiten `Microsoft Foundry` y `Foundry`, sin distinguir mayusculas y minusculas y eliminando espacios externos. Es una excepcion local tras observar respuestas aceptadas y lecturas transitorias `Unblocked` que posteriormente volvieron a `Blocked`; no demuestra una prohibicion de la API. Esos agentes quedan como `SKIPPED_PLATFORM`, con el motivo en `Message`, sin consultas, POST, verificaciones ni confirmaciones para ellos, tambien con `-WhatIf`. Deben gestionarse desde el portal y comprobar que el desbloqueo persista; el portal tampoco garantiza que no se vuelvan a bloquear.

Los demas agentes siguen procesandose con los controles habituales; no se limita `Unblock` solo a Studio o Builder. La consola y el plan cuentan solo los elegibles para actuar y el resumen conserva los omitidos. La omision no activa `-StopOnError`. Si todos son Foundry, se genera el reporte de omisiones y termina sin solicitudes al catalogo. Los prerrequisitos de sesion siguen siendo obligatorios. `Block`, `Validate`, `Delete` y `VerifyDeleteOnly` conservan su comportamiento.

### 5. Simular la eliminacion

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Delete `
    -ConfirmDelete `
    -WhatIf
```

`-ConfirmDelete` es obligatorio incluso con `-WhatIf`. No se requiere bloqueo previo. La simulacion no solicita la palabra de confirmacion ni envia solicitudes de escritura. Solo simula agentes de Copilot Studio, Agent Builder y Foundry; los de otras plataformas quedan como `SKIPPED_PLATFORM`.

El bloqueo previo era una politica preventiva del script, no un requisito de Graph verificado en la documentacion oficial. Esa condicion se retiro tanto de la prevalidacion como de la relectura inmediatamente anterior a la escritura.

### 6. Eliminar realmente

Ejecuta esta operacion solo despues de revisar los paquetes de destino, la validacion y la simulacion:

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Delete `
    -ConfirmDelete `
    -StopOnError
```

El aviso muestra la cantidad de agentes por eliminar y el tenant de destino. Se exige escribir una sola palabra de confirmacion:

```text
DELETE
```

Escribe exactamente `DELETE` despues de la prevalidacion contra Graph. No es necesario escribir la cantidad ni el GUID del tenant. La comparacion distingue mayusculas y minusculas. Despues se aplican las confirmaciones de PowerShell para las operaciones.

> `Delete` conserva la ruta del script original, pero esta operacion no figura en el indice publico actual consultado el 23 de noviembre de 2026. No se garantiza su disponibilidad o soporte. El script lo advierte y solo corrobora ausencia del catalogo despues de tres rondas consecutivas con HTTP 404 tanto en `v1.0` como en `beta`. Esto no demuestra una eliminacion permanente ni elimina la identidad Entra.

`Delete` solo procesa filas cuya plataforma sea `Copilot Studio`, `Microsoft 365 Copilot Agent Builder` (alias `Agent Builder in Microsoft 365 Copilot`) o `Foundry` (alias `Microsoft Foundry`), sin distinguir mayusculas y minusculas y eliminando espacios externos. Foundry usa las mismas confirmaciones que Studio y Builder y mantiene su control previo de Foundry Owner; no se elimina mediante una API de Azure ni se afirma que se borren recursos de Foundry. La exclusion de Foundry en `Unblock` sigue vigente. Omite las demas plataformas, como SharePoint, sin consultarlas, eliminarlas ni verificarlas. La consola indica cuantos agentes son elegibles y cuantos se omiten; el plan y las confirmaciones cuentan solo los elegibles. La omision no activa `-StopOnError`. Si no queda ninguno, finaliza con el reporte de omisiones, sin pedir confirmacion. La validacion local del CSV y los prerrequisitos de sesion siguen siendo obligatorios.

> [!IMPORTANT]
> **Delete no realiza validacion posterior automatica.** Conserva la prevalidacion del lote y la relectura inmediatamente anterior a cada DELETE. Despues del envio no consulta ese paquete, no espera cinco minutos ni muestra progreso de verificacion. Una respuesta aceptada queda como **`ACCEPTED`**, no `CONFIRMED`. Un timeout o fallo de servidor con desenlace desconocido queda como **`REQUEST_UNCERTAIN`** y provoca un error final, sin reenvio ni reconciliacion automatica. `-StopOnError` detiene tambien los siguientes envios ante ese desenlace incierto.

### 7. Volver a verificar eliminaciones sin repetir DELETE

Si quedan agentes pendientes, usa el reporte de la ejecucion anterior:

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -Action Delete `
    -VerifyDeleteOnly `
    -DeleteReportPath '.\Results\Agent365-Delete-<fecha>-<RunId>.csv' `
    -TenantId '<GUID-del-tenant>'
```

Este modo **es opcional y debe ejecutarse explicitamente**; Delete nunca lo inicia automaticamente. **Solo envia GET**: no requiere `-CsvPath` ni admite `-ConfirmDelete` o `-WhatIf`, no solicita la palabra `DELETE` y usa permisos de lectura. Inicia comprobaciones con un limite conjunto de cinco minutos. Crea un reporte nuevo y conserva el original. Tambien puede recibir un reporte generado por una verificacion anterior.

Antes de autenticar valida las columnas, un unico `RunId`, el tenant esperado, la accion `Delete`, los identificadores y los nombres. Agrupa por `PackageId` y solo toma agentes con evidencia de un intento (`INTENT`, `ACCEPTED`, `REQUEST_UNCERTAIN`) o de una verificacion previa; excluye los que quedaron unicamente planificados o rechazados antes del envio. Puede volver a comprobar agentes previamente confirmados. Los reportes antiguos sin las columnas nuevas de observaciones tambien son compatibles.

Un reporte no esta firmado y debe revisarse antes de usarlo. No demuestra por si solo que se ejecuto una eliminacion. Si el paquete aun existe, el modo verifica ID, nombre, tipo y que Graph informe una plataforma no vacia. Los nuevos reportes conservan la plataforma en `CsvPlatform`, que tambien se compara con Graph reconociendo las equivalencias documentadas de Agent Builder y Foundry. Si un mismo paquete tiene plataformas contradictorias en el reporte, se rechaza antes de autenticar. Los reportes antiguos sin esa columna siguen siendo compatibles: solo para los agentes sin plataforma registrada se omite su comparacion, se muestra una advertencia y no se asume Copilot Studio. No se reconstruye el publicador ni la identidad Entra porque los reportes no contienen esos datos. Nunca utiliza el reporte para autorizar nuevas escrituras.

## Parametros

| Parametro | Predeterminado | Descripcion |
| --- | --- | --- |
| `-CsvPath` | Obligatorio para ejecucion normal | Ruta de un archivo CSV existente; no se usa con `-VerifyDeleteOnly`. |
| `-VerifyDeleteOnly` | Desactivado | Solo para `-Action Delete`. Revalida ausencia desde un reporte anterior, sin enviar escrituras. |
| `-DeleteReportPath` | Obligatorio con `-VerifyDeleteOnly` | Reporte CSV de una eliminacion o verificacion previa, del mismo tenant. |
| `-TenantId` | Obligatorio | GUID no vacio del tenant esperado; debe coincidir con la sesion. |
| `-Action` | Obligatorio | `Validate`, `Block`, `Unblock` o `Delete`. |
| `-ReadApiVersion` | `v1.0` | Version utilizada para consultar los paquetes: `v1.0` o `beta`. Solo `-VerifyDeleteOnly` contrasta ambas versiones al verificar ausencia. |
| `-WriteApiVersion` | `beta` | Las acciones de escritura exigen `beta`; se rechaza `v1.0` antes de autenticar. |
| `-ConfirmDelete` | Desactivado | Obligatorio para enviar eliminaciones, incluso en simulacion; no sustituye la palabra de confirmacion ni la confirmacion de PowerShell. No se admite con `-VerifyDeleteOnly`. |
| `-AllowAnyInputCount` | Desactivado | Conservado por compatibilidad; sin efecto. |
| `-SkipNameValidation` | Desactivado | Omite solo la comparacion del nombre del CSV con Graph. Exige nombre no vacio en ambos y mantiene las demas comprobaciones. Se muestra una advertencia antes de ejecutar cambios. |
| `-StopOnError` | Desactivado | Detiene los siguientes envios ante un error o un DELETE con desenlace incierto, sin verificar las solicitudes ya enviadas. Para `Block` y `Unblock`, tambien detiene los siguientes cambios ante un estado no confirmado. Un error de prevalidacion siempre impide iniciar cambios. Un fallo de auditoria siempre detiene el script. |
| `-ReportFolder` | `Results` junto al script | Se crea automaticamente con sus directorios padres. Una ruta relativa indicada explicitamente se resuelve respecto de la ubicacion actual de PowerShell. |
| `-WhatIf` | Desactivado | Simula las mutaciones mediante `ShouldProcess`. |
| `-Confirm` | Segun PowerShell | Controla las confirmaciones de `ShouldProcess`. `-Confirm:$false` no omite la palabra exigida para eliminar. |

## API utilizada

El script construye las siguientes solicitudes sobre `https://graph.microsoft.com`:

| Accion | Metodo | Ruta |
| --- | --- | --- |
| Consulta previa y `Validate` | `GET` | `/{ReadApiVersion}/copilot/admin/catalog/packages/{Title ID}` |
| `Block` | `POST` | `/{WriteApiVersion}/copilot/admin/catalog/packages/{Title ID}/block` |
| `Unblock` | `POST` | `/{WriteApiVersion}/copilot/admin/catalog/packages/{Title ID}/unblock` |
| `Delete` | `DELETE` | `/{WriteApiVersion}/copilot/admin/catalog/packages/{Title ID}` |

`Block`, `Unblock` y `Delete` comparten los controles de identidad y las equivalencias documentadas de Agent Builder y Foundry: se aplican en la prevalidacion, inmediatamente antes de escribir y al verificar un paquete que sigue presente. No se cambian las rutas segun la plataforma ni se omiten discrepancias reales. Aceptar una plataforma en el CSV no garantiza que Graph permita todas las acciones sobre ella.

Las operaciones administrativas dependen de Graph beta y su contrato puede cambiar. Su uso en aplicaciones de produccion no esta soportado segun la documentacion de la API beta. Verifica la disponibilidad y los permisos aplicables antes de ejecutar cambios.

Antes de invocar el SDK, se valida que la URI absoluta corresponda al catalogo de `graph.microsoft.com` mediante HTTPS. Al SDK se le proporciona solamente la ruta relativa, como `/v1.0/copilot/admin/catalog/packages/{id}`, para conservar su entorno de autenticacion.

Referencias oficiales:

- [Obtener detalles y permisos de lectura](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/copilotpackagedetail-get).
- [Propiedades del paquete e isBlocked](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/resources/copilotpackage).
- [Block](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/copilotpackage-block) y [Unblock](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/copilotpackage-unblock).
- [Indice actual de operaciones](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/overview).
- [Eliminar agentes desde el centro de administracion](https://learn.microsoft.com/en-us/microsoft-agent-365/admin/agent-actions#delete-agents): el procedimiento del portal no incluye un bloqueo previo; no debe confundirse con un contrato confirmado del endpoint `DELETE` utilizado por este script.

## Reportes y manejo de errores

El script crea `Agent365-{Action}-{yyyyMMdd-HHmmss}-{RunId}.csv` antes de consultar los paquetes. La ruta incluye un GUID para evitar colisiones. Persiste eventos durante la ejecucion y muestra el ultimo evento de cada paquete como resumen.

La consola indica la cantidad de agentes leidos del CSV, el avance de prevalidacion y de ejecucion (`agente N de total`), y el modo: validacion de solo lectura, simulacion o aplicacion de cambios. El resumen final cuenta agentes unicos por su ultimo resultado, no solicitudes HTTP ni filas del reporte. Por ejemplo, una simulacion de tres agentes muestra `Resultado WHATIF: 3 agentes.` y dos DELETE aceptados muestran `Resultado ACCEPTED: 2 agentes.` Solo una verificacion explicita puede producir `CONFIRMED` para Delete. Los errores, agentes no procesados y desenlaces desconocidos se cuentan por separado; no se presentan como eliminaciones confirmadas.

Las tablas de consola usan un ancho maximo de 80 caracteres y ajustan los textos largos en varias lineas, sin recortarlos. La entrada muestra agente e ID; el plan agrega el estado. El resumen final muestra solo `Agente` (nombre e ID en lineas separadas), `Resultado` y `HTTP`. Si Graph no devolvio un nombre validado, se muestra el del CSV. Los mensajes completos de `ERROR`, `UNCONFIRMED` y `REQUEST_UNCERTAIN` aparecen debajo de la tabla, con ID y fase. Los campos omitidos de la consola siguen disponibles en el reporte CSV, cuyo formato no cambia.

El reporte contiene varias filas por paquete, con las fases `PLAN`, `PRECHECK`, `EXECUTE` y `VERIFY`:

`TimestampUTC`, `RunId`, `TenantId`, `PackageId`, `CsvName`, `GraphName`, `PreviousStatus`, `CurrentStatus`, `Action`, `Phase`, `Result`, `HttpStatus`, `RequestId`, `ClientRequestId` y `Message`.

Solo los reportes de `Delete` agregan `ApiVersion`, `VerificationAttempt`, `VerificationRound`, `Consecutive404`, `SourceReport` y `CsvPlatform`. Cada consulta de verificacion registra hora, version, HTTP e identificadores de correlacion disponibles. `Consecutive404` cuenta rondas completas con ausencia en ambas versiones; en una observacion individual indica las rondas acumuladas antes de completar la ronda actual. `SourceReport` identifica el reporte de entrada en modo de solo verificacion. `CsvPlatform` conserva la plataforma del CSV original; al volver a verificar desde un reporte puede usar su nombre canonico y queda vacia si el reporte antiguo no la incluye. Los formatos y comportamientos de `Validate`, `Block` y `Unblock` no cambian.

En Delete normal no se generan eventos `VERIFY`; las columnas de verificacion se conservan por compatibilidad con reportes anteriores y con `-VerifyDeleteOnly`.

| Resultado | Significado |
| --- | --- |
| `PLANNED` | Entrada registrada antes de la prevalidacion. |
| `VALID` | Validacion de solo lectura completada. |
| `VALID_WITH_WARNINGS` | Paquete y estado validados, pero Graph no informo la identidad Entra indicada en el CSV. No bloquea por si solo las acciones. |
| `PRECHECK_OK` | Paquete validado para el plan; no significa que se haya modificado. |
| `SKIPPED_PLATFORM` | Desde CSV: plataforma distinta de Copilot Studio, Agent Builder o Foundry en Delete, o Foundry en Unblock. No se consulta ni modifica el paquete. No es un error ni un cambio confirmado. |
| `IDENTITY_WARNING` | Advertencia persistida antes de una posible escritura porque no pudo corroborarse la identidad Entra. Los demas controles siguen activos. |
| `NOT_PROCESSED` | No se intento el cambio por cancelacion del lote o interrupcion previa. |
| `INTENT` | Intencion persistida antes de enviar una escritura. Sin eventos posteriores, el resultado es desconocido. |
| `ACCEPTED` | Graph acepto la solicitud; todavia no se ha confirmado el estado. |
| `REQUEST_UNCERTAIN` | Error de transporte o servidor con desenlace incierto. No se repite la escritura. Delete no consulta el estado y termina con error; Block/Unblock mantienen la comprobacion posterior. |
| `OBSERVED_ABSENT` | Solo Delete: una consulta devolvio HTTP 404; no confirma por si sola la ausencia. |
| `OBSERVED_PRESENT` | Solo Delete: una consulta aun devuelve el paquete. Reinicia las rondas consecutivas de ausencia. |
| `VERIFICATION_ERROR` | Solo Delete: fallo una consulta o la comprobacion de identidad. Nunca se interpreta como ausencia. |
| `API_DISCREPANCY` | Solo Delete: v1.0 y beta devuelven resultados diferentes en la misma ronda. No confirma ausencia. |
| `CONFIRMED` | Block/Unblock: una consulta posterior observo el estado solicitado. Solo Delete con `-VerifyDeleteOnly`: tres rondas consecutivas con HTTP 404 en v1.0 y beta corroboraron ausencia del catalogo. No prueba propagacion a todos los clientes ni purga. |
| `UNCONFIRMED` | No se pudo confirmar el resultado. Provoca un error final. |
| `NO_CHANGE` | El paquete ya tenia el estado solicitado; no se envio una escritura. |
| `WHATIF` | Simulacion; no se envio una escritura. |
| `DECLINED` | El usuario rechazo la confirmacion o no escribio la palabra exigida para eliminar. |
| `ERROR` | Fallo una consulta, una validacion o una solicitud de cambio. |

Consideraciones:

- Las escrituras del reporte son deliberadas incluso con `-WhatIf`. Si no puede persistir un evento, el script se detiene aunque no se indique `-StopOnError`.
- Los errores locales o de autenticacion pueden ocurrir antes de crear el reporte.
- Si el proceso termina inesperadamente, los eventos ya exportados permanecen, aunque la ultima escritura del archivo podria quedar incompleta. Revisa cualquier `INTENT` sin desenlace antes de reejecutar.
- Cada solicitud registra el codigo HTTP real y los identificadores de correlacion disponibles; no se registran tokens.
- Las lecturas HTTP 429, 500, 502, 503 y 504 permiten hasta tres reintentos adicionales, con espera exponencial y respeto de `Retry-After`. Si el servidor pide esperar mas de 30 segundos, no se reintenta en esa ejecucion.
- Las escrituras nunca se reintentan automaticamente, ni siquiera ante HTTP 429. Un timeout o determinados fallos de servidor activan verificacion solo para Block/Unblock. En Delete se informa desenlace desconocido, sin consultas posteriores.
- Para evitar reintentos duplicados, cada solicitud desactiva temporalmente los reintentos del SDK y fija su timeout en 60 segundos. La configuracion previa se restaura en `finally`.
- La verificacion de `Block` y `Unblock` realiza hasta cinco consultas separadas por dos segundos por agente.
- `Delete` envia las eliminaciones secuencialmente, manteniendo los controles y confirmaciones previos de cada paquete. Finaliza sin consultas posteriores, espera de propagacion ni barra de verificacion. Con `-StopOnError`, un error o desenlace incierto detiene los envios restantes; los anteriores no se verifican ni se revierten.
- Solo `-VerifyDeleteOnly` inicia una ventana conjunta de cinco minutos, con rondas separadas por cinco segundos y barra `Write-Progress` de tiempo, rondas, consultas y resultados. Se actualiza durante las pausas y entre consultas; una solicitud HTTP en curso puede exceder el limite antes de retornar. No se inician nuevas consultas despues del limite.
- Cada ronda de `-VerifyDeleteOnly` consulta el mismo `PackageId` en `v1.0` y `beta`. Tres rondas consecutivas con HTTP 404 en ambas versiones producen `CONFIRMED`. Un HTTP 200 reinicia el contador; una discrepancia se audita y sigue pendiente. Los errores de consulta o identidad terminan la verificacion de ese agente como `UNCONFIRMED`. No se consulta el listado completo del catalogo.
- Un `DELETE` con HTTP 204 finaliza como `ACCEPTED`, sin afirmar ausencia corroborada. La verificacion explicita puede finalizar como `CONFIRMED` o `UNCONFIRMED`; este ultimo provoca error. Revisa el reporte y el servicio antes de repetir cualquier eliminacion.
- El lote no es una transaccion. La prevalidacion evita problemas detectables de antemano, pero un fallo posterior puede dejar cambios parciales. No hay rollback automatico.
- La relectura previa reduce el riesgo de cambios concurrentes; no proporciona un bloqueo o una actualizacion condicional atomica.
- Protege el reporte: contiene nombres e identificadores de agentes y del tenant. No es un registro firmado ni resistente a manipulaciones.

## Pruebas aisladas

Ejecuta desde esta carpeta:

```powershell
.\tests\Invoke-Agent365FilteredAction.Tests.ps1
```

La suite usa funciones simuladas para Graph y autenticacion, respuestas HTTP locales y reportes temporales que elimina al finalizar. No requiere Pester ni realiza llamadas reales a Graph. Cubre tenant, permisos, prevalidacion completa, identidad incompleta, simulacion, auditoria, reintentos, cambios concurrentes y verificacion posterior. No sustituye las pruebas de integracion en no produccion.

Para comprobar ademas la compatibilidad con el SDK instalado:

```powershell
.\tests\Invoke-Agent365FilteredAction.Sdk.Tests.ps1
```

Esta segunda suite requiere `Microsoft.Graph.Authentication` y ejecuta sus comandos reales con un transporte HTTP en memoria y un contexto sintetico, sin tokens ni autenticacion real. Comprueba que las solicitudes no alteren el entorno `Global`, que se restaure la configuracion HTTP y que se rechacen destinos no permitidos. Restaura el estado previo del SDK al finalizar.

## Solucion de problemas

### Invalid URI durante la prevalidacion

Si el reporte indica `Invalid URI: The format of the URI could not be determined`, no asumas que el `Title ID` del CSV sea incorrecto. Se reprodujo en `Microsoft.Graph.Authentication` 2.41.2 que una solicitud con URI absoluta cambia el entorno interno del SDK y lo deja sin su endpoint de autenticacion. Reconstruir posteriormente el cliente HTTP puede fallar aunque la URI del paquete sea valida.

El script utiliza ahora rutas relativas al invocar el SDK para evitar esa alteracion. Si la consola ya estuvo afectada, actualiza el script y restablece la conexion en esa misma consola antes de volver a validar:

```powershell
Disconnect-MgGraph

Connect-MgGraph `
    -TenantId '<GUID-del-tenant>' `
    -Environment Global `
    -Scopes 'CopilotPackages.Read.All' `
    -NoWelcome

.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Validate
```

El error final de prevalidacion incluye ahora la causa por paquete, ademas de la ruta del reporte. Si persiste el problema despues de restablecer la sesion, conserva ese mensaje y el reporte para investigarlo; no desactives las validaciones de identidad ni repitas escrituras de desenlace incierto.

