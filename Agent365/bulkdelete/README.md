# Administracion de agentes de Agent 365 desde CSV

[Invoke-Agent365FilteredAction.ps1](./Invoke-Agent365FilteredAction.ps1) permite validar, bloquear y desbloquear paquetes mediante Microsoft Graph, y eliminar agentes de Copilot Studio mediante Power Platform API, usando un CSV exportado desde **Microsoft 365 admin center > Agents > Registry**.

> **Este es un script de prueba, no una solucion certificada para produccion.** Se proporciona tal cual, sin garantias de funcionamiento o idoneidad para un entorno especifico. Debe probarse y validarse en un entorno controlado de no produccion antes de implementarlo o ejecutarlo en produccion.

## Matriz de operaciones por plataforma

> [!IMPORTANT]
> Esta tabla describe **lo que permite el script**, no una certificacion de compatibilidad de Microsoft Graph por plataforma. Una operacion habilitada puede ser rechazada por el servicio o no mantenerse aplicada.

| Plataforma del agente | `Validate` | `Block` | `Unblock` | `Delete` | `Delete -VerifyDeleteOnly` |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Copilot Studio** | Lectura | Habilitado | Habilitado | Power Platform API | Solo catalogo |
| **Microsoft 365 Copilot Agent Builder** | Lectura | Habilitado | Habilitado | Omitido | Solo catalogo |
| **Microsoft Foundry / Foundry** | Omitido | Omitido | Omitido | Omitido | Lectura |
| **SharePoint** | Omitido | Omitido | Omitido | Omitido | Lectura |
| **Otras plataformas no vacias** | Omitido | Omitido | Omitido | Omitido | Lectura |

**Como interpretar la tabla**

- **Lectura:** consulta y comprueba los datos, sin modificar agentes. `VerifyDeleteOnly` usa un reporte anterior con evidencia de intento de eliminacion, no el CSV de agentes.
- **Habilitado:** el script permite intentar la operacion, sujeto a identidad, permisos, confirmaciones y respuesta de Graph. No garantiza soporte del servicio para todas las plataformas.
- **Power Platform API:** `Delete` intenta la eliminacion permanente del agente de Copilot Studio en su entorno. No es la misma operacion que eliminar el registro desde el centro de administracion.
- **Omitido / no soportado en el script:** registra `SKIPPED_PLATFORM`, sin consultar ni modificar ese paquete. Tambien aplica a `-WhatIf`; los demas agentes elegibles siguen procesandose.
- **Alias:** `Agent Builder in Microsoft 365 Copilot` equivale a `Microsoft 365 Copilot Agent Builder`; `Microsoft Foundry` equivale a `Foundry`.

> **Alcance:** Validate, Block y Unblock procesan Copilot Studio y Agent Builder. Delete procesa solo Copilot Studio; omite Agent Builder, Foundry y otras plataformas. `VerifyDeleteOnly` consulta el catalogo Graph y no prueba que se haya eliminado un agente de Power Platform.

## Diagrama de funcionamiento

GitHub muestra este bloque Mermaid como un diagrama grafico. Representa el flujo principal desde el CSV; las solicitudes se envian individualmente, con pausas y bloques configurables, **no mediante Graph `$batch`**.

```mermaid
flowchart TD
    CSV["CSV exportado y depurado<br/>Solo los agentes que se quieren administrar"]
    LOCAL["Validacion local<br/>Columnas, IDs, duplicados y tenant esperado"]
    FILTER["Seleccion por accion y plataforma<br/>Validate / Block / Unblock: Studio y Builder<br/>Delete: solo Studio con IDs requeridos"]
    AUTH["Comprobar modulo, sesion Graph y permisos<br/>Reutilizar sesion o solicitar autenticacion"]
    PP["Para Delete con filas elegibles:<br/>autenticacion separada en Power Platform"]
    AUDIT["Crear reporte incremental<br/>Registrar plan y agentes omitidos"]
    READ["Prevalidar todos los agentes elegibles<br/>GET Graph: identidad, nombre y estado"]
    OK{"Prevalidacion sin errores?"}
    STOP["Cancelar cambios de todo el lote<br/>Registrar errores y pendientes"]
    ACTION{"Accion?"}
    VALID["Validate: solo lectura<br/>Clasificar validados, no bloqueados y advertencias"]
    SIM{"WhatIf?"}
    DRY["Simular sin modificar agentes<br/>Registrar WHATIF"]
    CONFIRM{"Confirmacion del operador?<br/>Delete exige ademas ConfirmDelete<br/>y escribir DELETE"}
    DECLINE["No enviar cambios<br/>Registrar rechazo"]
    CHECK["Releer en Graph y comprobar identidad<br/>Rechazar cambios respecto del plan"]
    WRITE{"Operacion?"}
    STATE{"Block / Unblock:<br/>Ya tiene el estado solicitado?"}
    NOCHANGE["NO_CHANGE<br/>No enviar escritura"]
    BLOCK["POST Graph beta<br/>Block / Unblock"]
    VERIFY["Consultar Graph para verificar el estado<br/>CONFIRMED o UNCONFIRMED"]
    DELETE["Delete: DELETE Power Platform<br/>HTTP 204: ACCEPTED<br/>Sin verificacion posterior automatica"]
    REPORT["Salida de la ejecucion<br/>Auditoria incremental y detalle por agente<br/>Inventarios separados: Validate, Block y Delete<br/>Tabla resumen adicional: Validate y Block"]

    CSV --> LOCAL --> FILTER --> AUTH --> PP --> AUDIT --> READ --> OK
    OK -->|No| STOP --> REPORT
    OK -->|Si| ACTION
    ACTION -->|Validate| VALID --> REPORT
    ACTION -->|Block / Unblock / Delete| SIM
    SIM -->|Si| DRY --> REPORT
    SIM -->|No| CONFIRM
    CONFIRM -->|No| DECLINE --> REPORT
    CONFIRM -->|Si| CHECK --> WRITE
    WRITE -->|Block / Unblock| STATE
    STATE -->|Si| NOCHANGE --> REPORT
    STATE -->|No| BLOCK --> VERIFY --> REPORT
    WRITE -->|Delete| DELETE --> REPORT

    classDef input fill:#dbeafe,stroke:#2563eb,color:#111827
    classDef control fill:#fef3c7,stroke:#d97706,color:#111827
    classDef readonly fill:#dcfce7,stroke:#16a34a,color:#111827
    classDef destructive fill:#fee2e2,stroke:#dc2626,color:#111827
    class CSV,REPORT input
    class OK,ACTION,SIM,CONFIRM,WRITE,STATE control
    class READ,VALID,DRY,VERIFY readonly
    class STOP,DELETE destructive
```

- Las filas fuera del alcance se auditan como omitidas, sin consultar ni modificar esos agentes. La reanudacion tambien excluye los intentos previos.
- Un fallo local o de autenticacion inicial detiene el flujo antes de crear la auditoria. Los errores posteriores se registran cuando sea posible; el diagrama no muestra todas las rutas de error.
- Las escrituras nunca se reintentan automaticamente. Un resultado incierto requiere revision; no hay rollback automatico. `WhatIf` realiza lecturas y genera reportes.
- `Validate` no garantiza autorizacion para bloquear. Para `Delete`, Graph tampoco verifica la relacion entre `Title ID` y `Environment Id / Bot Id`; hay que comprobarla independientemente.
- **Modo separado `Delete -VerifyDeleteOnly`:** recibe un reporte historico de DELETE Graph, no el CSV. Solo consulta Graph para corroborar ausencia del catalogo; no elimina agentes ni demuestra eliminacion en Power Platform.

## Flujo recomendado

1. Revisa los [requisitos](#requisitos) y el CSV; conserva exclusivamente los agentes que quieres administrar.
2. Identifica el GUID del tenant correcto y proporciona ese GUID mediante `-TenantId` en cada ejecucion.
3. Ejecuta `Validate` y revisa todos los resultados antes de continuar.
4. Simula la accion elegida con `-WhatIf`, por ejemplo `Block -WhatIf` o `Delete -ConfirmDelete -WhatIf`, y revisa el plan y el reporte.
5. Ejecuta la accion real solo despues de revisar la simulacion. Para Block/Unblock, comprueba `CONFIRMED` o `NO_CHANGE`. Para Delete, comprueba el resultado en Power Platform antes de repetir una eliminacion.
6. Evalua `Delete` solo en un entorno de prueba y tras comprobar su disponibilidad. Es permanente y puede eliminar tambien la identidad Entra asociada. No reejecutes operaciones con desenlace incierto sin investigar.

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

> La API de eliminacion de Copilot Studio elimina el agente del entorno y tambien puede eliminar su identidad Entra o registro de aplicacion asociado. El `Title ID` no es el `Bot Id`.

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
- Para `Validate`, `Delete` y `Delete -VerifyDeleteOnly`: `CopilotPackages.Read.All` o `CopilotPackages.ReadWrite.All`, con el consentimiento correspondiente.
- Para `Block` y `Unblock`: una sesion **Delegated**, una cuenta autorizada y `CopilotPackages.ReadWrite.All`. El script no admite estas escrituras con una sesion de aplicacion.
- Para `Delete` con filas elegibles: modulo `MSAL.PS`, `-PowerPlatformClientId`, sesiones Graph y Power Platform **Delegated** de la misma cuenta y tenant, y una aplicacion con `CopilotStudio.AdminActions.Invoke` concedido en Power Platform API. La cuenta debe tener uno de los roles que indica la [guia oficial](https://learn.microsoft.com/en-us/microsoft-copilot-studio/admin-api-delete). Tambien se requiere la autenticacion Power Platform con `-WhatIf`. El script solicita el token una vez por ejecucion; no lo renueva automaticamente y rechaza nuevos DELETE si le queda un minuto o menos de vigencia.
- Permisos para crear o escribir en la ruta de reportes, incluso con `-WhatIf`. No es necesario crear previamente las carpetas.
- Un export CSV con los identificadores reales de los paquetes.

Si el modulo no esta instalado:

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
Install-Module MSAL.PS -Scope CurrentUser # Solo para Delete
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

Estas comprobaciones no certifican la licencia, los roles administrativos de Microsoft 365 ni la disponibilidad de los endpoints: Graph evalua cada solicitud. Debes verificar que el GUID que proporcionas corresponda al tenant que deseas administrar.

### Plataformas omitidas

Foundry se omite en las cuatro acciones. No se requiere Foundry Owner ni Foundry resource Id. Agent Builder tambien se omite para `Delete`. Las omisiones se reflejan en el reporte.

## Formato y validaciones del CSV

El archivo debe estar delimitado por comas e incluir estas columnas:

| Columna | Uso |
| --- | --- |
| `Title ID` | Identificador del paquete utilizado en las solicitudes a Graph. |
| `Name` | Nombre que se compara con el devuelto por Graph. |
| `Status` | Estado del export; se muestra como informacion, no filtra acciones. |
| `Publisher` | Columna requerida; si tiene valor, debe coincidir exactamente con `publisher` de Graph. |
| `Publisher Type` | Informativo; no se restringe a `LOB`. La columna sigue siendo requerida. |
| `Platform` | Validate, Block y Unblock procesan Copilot Studio y Agent Builder. Delete procesa solo Copilot Studio. Las demas plataformas o valores vacios se omiten. |
| `Entra agent ID` | Columna requerida; su valor puede estar vacio salvo para Delete. Se compara con `agentIdentityId` de Graph cuando esta disponible. Para Delete debe tener formato GUID y coincidir con Graph. |
| `Environment Id`, `Bot Id` | Columnas adicionales para Delete de Copilot Studio; las filas sin estos valores se omiten. No se deducen del `Title ID` ni del nombre. Se admite, por ejemplo, un entorno `Default-<GUID>`. |
| `Foundry resource Id` | No requerida ni utilizada: Foundry queda fuera del alcance. |

Ejemplo con identificadores ficticios, no aptos para ejecutar operaciones reales:

```csv
Title ID,Name,Status,Publisher,Publisher Type,Platform,Entra agent ID
T_ejemplo-001,Agente Demo Uno,Available,Contoso,LOB,Copilot Studio,
T_ejemplo-002,Agente Demo Dos,Available,Contoso,LOB,Copilot Studio,
```

Controles aplicados antes de procesar los agentes:

- El CSV debe contener registros y todas las columnas requeridas.
- Los `Title ID` no pueden estar vacios ni duplicados. Para Studio y Builder se admiten identificadores `T_` y `P_` con el formato esperado. Se usa el valor exacto; nunca se convierte un prefijo en otro.
- Se eliminan espacios al inicio y al final de los valores para las comprobaciones. No se corrigen prefijos ni caracteres escapados: `T\_` no se convierte a `T_` y se rechaza para plataformas elegibles.
- Una plataforma vacia o distinta de Studio/Builder se registra como `SKIPPED_PLATFORM`; no se infiere su plataforma ni se consulta Graph.
- Se muestran las cantidades elegibles y omitidas. El filtro no se aplica a `-VerifyDeleteOnly`, que consulta reportes sin escrituras. La restriccion de plataforma es una politica del script, no una prohibicion de Graph.
- Se rechazan nombres vacios.
- Se consultan todos los paquetes antes de modificar cualquiera. Un error de prevalidacion cancela las escrituras del lote completo.
- Graph debe devolver el mismo `id`, un nombre no vacio, un `type` no vacio, una plataforma no vacia que coincida con el CSV y un `isBlocked` booleano. No se restringen los tipos a `lob` o `custom`, ni las plataformas a `Copilot Studio`, ni se asume una equivalencia con `Publisher Type` del CSV. Se admiten lotes con distintas plataformas. Aceptar un tipo o plataforma no garantiza que Graph admita todas las acciones para ese paquete; los rechazos del servicio se registran como errores. El alcance sigue siendo los paquetes expuestos por esta API, no todos los recursos de sus plataformas de origen.
- El nombre debe coincidir con `Name`, incluyendo mayusculas y minusculas, salvo que se indique `-SkipNameValidation`. Este parametro nunca permite un nombre ausente en Graph.
- Se compara tambien `publisher` si el CSV proporciona ese valor.
- Si el CSV proporciona `Entra agent ID` y Graph devuelve `agentIdentityId`, deben coincidir. Una diferencia real cancela la prevalidacion del lote, incluso con `-SkipNameValidation`.
- Si Graph omite `agentIdentityId` o lo devuelve nulo o vacio, `Validate` devuelve `VALID_WITH_WARNINGS` y Block/Unblock conservan la advertencia. No se afirma que la identidad Entra haya sido verificada.
- En `Delete` se exige identidad Entra corroborada en Graph, nombre exacto y los tres IDs presentes y no ambiguos. Se omiten como `SKIPPED_IDENTITY` las filas con datos ausentes, invalidos o duplicados; `-SkipNameValidation` no se admite.
- **Graph no verifica que `Environment Id` y `Bot Id` correspondan al `Title ID`.** Esa relacion proviene del CSV: comprobala independientemente antes de ejecutar la eliminacion. No infieras la correspondencia por nombre.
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

Para `Block` y `Unblock`, conecta con `CopilotPackages.ReadWrite.All`. Power Platform requiere autenticacion y permisos separados para eliminar. Si ya existe una sesion Graph de otro tenant o con permisos insuficientes, el script se detiene: **no cambia automaticamente de tenant ni agrega permisos a una sesion existente**.

### Autenticacion repetida o cancelada

`InteractiveBrowserCredential authentication failed: User canceled authentication` significa que el SDK necesito iniciar sesion o renovar la autenticacion y el proceso interactivo se cancelo. Tener un contexto en `Get-MgContext` no demuestra que su token siga siendo utilizable. La captura por si sola no permite distinguir entre una sesion revocada, problemas del navegador o requisitos de MFA/acceso condicional.

El script configura reintentos SDK en cero y timeout de 60 segundos una sola vez para todo el lote, reutiliza el cliente entre consultas y escrituras, y restaura los valores originales al terminar, incluso ante errores. Si las opciones ya son las necesarias o todos los agentes se omiten, no las cambia. Las pruebas offline comprueban ese comportamiento con transporte sintetico, no la reutilizacion de credenciales reales.

La autenticacion repetida tambien se observo con llamadas directas a `Invoke-MgGraphRequest`, fuera del script. Por tanto, reducir la reconfiguracion del cliente no demuestra resolverla y la causa sigue sin confirmar. En las pruebas manuales de esta sesion, el usuario confirmo que la conexion con codigo de dispositivo en una terminal nueva de PowerShell funciono; esto no garantiza el mismo resultado en otros entornos. Hay que distinguir problemas de credenciales, consentimiento o politicas de autenticacion del resultado de la API. Un HTTP 403 tampoco queda resuelto necesariamente por cambiar el metodo de inicio de sesion.

Despues del primer error de autenticacion del SDK o HTTP 401, el script suspende las solicitudes a Graph durante el resto de esa ejecucion. Los agentes pendientes registran errores o verificaciones sin confirmar, sin repetir ventanas de autenticacion por cada agente. No reintenta escrituras ni cambia de cuenta automaticamente. Una nueva ejecucion permite volver a intentarlo despues de reparar la sesion.

Como alternativa para diagnosticar el inicio de sesion por navegador, abre una terminal nueva de PowerShell 7 y conecta mediante codigo de dispositivo antes de ejecutar el script:

```powershell
Set-MgRequestContext -MaxRetry 0 -ClientTimeout 60
Connect-MgGraph `
    -TenantId '<GUID-del-tenant>' `
    -Environment Global `
    -Scopes 'CopilotPackages.ReadWrite.All' `
    -ContextScope Process `
    -UseDeviceCode `
    -NoWelcome
```

Completa el inicio de sesion con el codigo que muestra el SDK, sin compartirlo. Para solo lectura, puedes usar `CopilotPackages.Read.All`. `Process` limita el contexto al proceso actual; `CurrentUser`, usado por la conexion automatica del script, permite persistir la cache protegida entre sesiones. Ninguno garantiza que nunca vuelva a pedir autenticacion. El codigo de dispositivo es una [alternativa oficial](https://learn.microsoft.com/en-us/powershell/microsoftgraph/authentication-commands?view=graph-powershell-1.0), no una solucion confirmada: MFA, acceso condicional y las restricciones del tenant siguen aplicandose. Si reutilizas una terminal con sesion previa, desconecta explicitamente con `Disconnect-MgGraph` antes de reconectar. Si ya hubo escrituras, revisa el reporte y el estado en el servicio antes de repetirlas. `-VerifyDeleteOnly` solo observa el catalogo Graph: no verifica la eliminacion en Power Platform.

## Ejemplos de ejecucion

### 0. Conectar mediante codigo de dispositivo

Abre una terminal nueva de **PowerShell 7**, situate en la carpeta del script y conecta antes de ejecutar cualquiera de los ejemplos. Sustituye el GUID por el tenant que administras:

```powershell
Set-MgRequestContext -MaxRetry 0 -ClientTimeout 60

Connect-MgGraph `
    -TenantId '<GUID-del-tenant>' `
    -Environment Global `
    -Scopes 'CopilotPackages.ReadWrite.All' `
    -ContextScope Process `
    -UseDeviceCode `
    -NoWelcome

Get-MgContext | Format-List TenantId, Environment, AuthType, Scopes
```

Completa el inicio de sesion en la direccion que indica la consola usando el codigo mostrado, sin compartirlo. Ejecuta las acciones en **esa misma terminal** para reutilizar la sesion.

Esta conexion solicita escritura porque los ejemplos incluyen Block y Unblock. Para ejecutar exclusivamente Validate o lecturas de Graph, puedes usar `CopilotPackages.Read.All`. Si ya conectaste solo con lectura y necesitas bloquear o desbloquear, ejecuta `Disconnect-MgGraph` y repite la conexion con `CopilotPackages.ReadWrite.All`; el script no agrega permisos automaticamente.

| Accion soportada | Ejemplo | Servicio y alcance |
| --- | --- | --- |
| `Validate` | [Validar sin modificar](#1-validar-sin-modificar-agentes) | GET Graph; Copilot Studio y Agent Builder. |
| `Block` | [Bloquear realmente](#3-bloquear-realmente) | POST Graph beta; Copilot Studio y Agent Builder. |
| `Unblock` | [Desbloquear](#4-desbloquear) | POST Graph beta; Copilot Studio y Agent Builder. |
| `Delete` | [Eliminar realmente](#6-eliminar-realmente) | DELETE Power Platform; solo Copilot Studio. Requiere ademas aplicacion, permisos y autenticacion Power Platform separados. |

Ejecuta cada ejemplo por separado segun la accion deseada; **no son una secuencia para ejecutar completa**. Los ejemplos reales conservan las confirmaciones de PowerShell. Foundry y las demas plataformas fuera del alcance se omiten.

### 1. Validar sin modificar agentes

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Validate
```

Consulta los paquetes y verifica los nombres. No envia solicitudes de bloqueo, desbloqueo ni eliminacion.

Al finalizar `Validate`, ademas del reporte incremental, genera dos CSV en la misma carpeta:

- `Agent365-Validate-<fecha>-<RunId>-Validados.csv`: agentes con resultado `VALID` o `VALID_WITH_WARNINGS`. Una advertencia no se presenta como validacion sin observaciones.
- `Agent365-Validate-<fecha>-<RunId>-NoValidados.csv`: errores, plataformas omitidas y agentes pendientes por una interrupcion. Los pendientes se marcan `NOT_PROCESSED`; no se confunden con errores devueltos por Graph.

Ambos conservan las columnas y los valores del inventario inicial y agregan `ValidationResult`, `ValidationReason` y `ValidationRunId`. Si el inventario ya incluye esas tres columnas de una validacion anterior, se actualizan con el resultado nuevo. La razon incluye el error, advertencia o motivo de omision; el RunId permite correlacionar el inventario con la auditoria. Puedes usar el CSV de validados como entrada para una simulacion posterior, pero no garantiza autorizacion de escritura ni que el estado siga igual.

Los dos archivos se crean incluso si uno queda sin agentes (conserva los encabezados), con `-WhatIf`, y al finalizar con errores de prevalidacion. No se generan si el CSV es invalido o falla la autenticacion inicial antes de crear el reporte; una terminacion forzada del proceso tampoco garantiza su generacion. No sustituyen la auditoria incremental. Si falla su escritura, se informa el error y se conserva la auditoria disponible. La consola muestra rutas y cantidades.

**No necesitas ejecutar `Connect-MgGraph` previamente:** si `Get-MgContext` no devuelve una sesion, `Validate` solicita autenticacion automaticamente en el tenant de `-TenantId`, con `CopilotPackages.Read.All` y contexto persistente `CurrentUser`. Completa el inicio de sesion y MFA si se requieren; despues continua la validacion. Si ya existe una sesion valida, la reutiliza. Una sesion Graph de otro tenant o con permisos insuficientes sigue provocando un error, sin cambiarla automaticamente. Foundry se omite y no solicita autenticacion Azure.

**No siempre aparecera una ventana:** con una sesion existente, la consola informa `Sesion de Graph existente validada: se reutiliza sin forzar autenticacion interactiva.` Incluso al llamar a `Connect-MgGraph`, el SDK puede reutilizar credenciales guardadas y solicitar interaccion solo si la necesita. Una consulta Graph con HTTP 200 confirma que esa solicitud ya se autentico.

Al finalizar `Validate`, incluso si falla la prevalidacion, muestra una **matriz compacta de operaciones** para Agent Builder, Copilot Studio y Foundry:

- **Lectura:** permiso OAuth de lectura detectado para Studio y Builder.
- **Intentable:** detecta `CopilotPackages.ReadWrite.All` y autenticacion `Delegated`. **No significa autorizado por el servicio**.
- **Sin RW / Delegated req:** falta el permiso OAuth de escritura o el tipo de sesion requerido.
- **PP separado:** Delete de Copilot Studio requiere autenticacion y permisos independientes en Power Platform.
- **Omitido:** operacion excluida por la politica del script, como todas las acciones sobre Foundry.

`Get-MgContext` expone **scopes OAuth, no roles RBAC de Microsoft 365**: la consola indica que estos roles no estan verificados. La matriz reutiliza la sesion y los resultados de prevalidacion, **sin consultas adicionales, autenticaciones ni cambios de permisos**. No acredita permisos para Power Platform ni garantiza que una operacion sea autorizada.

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

Usa la sesion con `CopilotPackages.ReadWrite.All` del paso 0. Este comando **no es una simulacion**: intenta bloquear los agentes elegibles del CSV y no requiere permisos de Power Platform.

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Block `
    -StopOnError
```

Tras validar todo el lote, se muestran los nombres, identificadores y estados obtenidos de Graph. PowerShell solicita confirmacion por tratarse de una operacion de impacto alto.

Antes de cada escritura, el paquete se consulta nuevamente. Se rechazan cambios de nombre y de `version` o `lastModifiedDateTime` cuando esas propiedades estaban presentes en la prevalidacion. Si el estado solicitado ya existe, no se envia la escritura.

Al finalizar, revisa la tabla resumen: `Bloqueos confirmados` indica estado bloqueado observado despues del envio y `Ya bloqueados (sin cambios)` indica que no hizo falta escribir. Comprueba los inventarios `Confirmados` y `NoConfirmados`; no reintentes automaticamente resultados inciertos.

### 4. Desbloquear

Requiere tambien la sesion con `CopilotPackages.ReadWrite.All` del paso 0.

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Unblock `
    -StopOnError
```

Agrega `-WhatIf` para simular antes de ejecutar la operacion real.

Unblock, al igual que Validate y Block, solo procesa Copilot Studio y Agent Builder. Foundry y otras plataformas se omiten y auditan sin consultas ni cambios, incluso con `-WhatIf`. Las omisiones no activan `-StopOnError`. Si no queda ningun agente elegible, finaliza sin confirmar acciones ni consultar paquetes. Los prerrequisitos Graph y las comprobaciones locales de integridad del CSV siguen siendo obligatorios.

### 5. Simular la eliminacion

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Delete `
    -ConfirmDelete `
    -PowerPlatformClientId '<GUID-de-la-aplicacion>' `
    -WhatIf
```

`-ConfirmDelete` es obligatorio incluso con `-WhatIf`. La simulacion no envia escrituras ni solicita la palabra de confirmacion. Para filas elegibles solicita autenticacion delegada de Power Platform y consulta Graph; simula solo Copilot Studio. Otras plataformas quedan como `SKIPPED_PLATFORM`.

El bloqueo previo era una politica preventiva del script, no un requisito de Graph verificado en la documentacion oficial. Esa condicion se retiro tanto de la prevalidacion como de la relectura inmediatamente anterior a la escritura.

### 6. Eliminar realmente

Ejecuta esta operacion solo despues de revisar los paquetes de destino, la validacion y la simulacion:

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' `
    -TenantId '<GUID-del-tenant>' `
    -Action Delete `
    -ConfirmDelete `
    -PowerPlatformClientId '<GUID-de-la-aplicacion>' `
    -StopOnError
```

El aviso muestra la cantidad de agentes por eliminar y el tenant de destino. Se exige escribir una sola palabra de confirmacion:

```text
DELETE
```

Escribe exactamente `DELETE` despues de la prevalidacion contra Graph. No es necesario escribir la cantidad ni el GUID del tenant. La comparacion distingue mayusculas y minusculas. Despues se aplican las confirmaciones de PowerShell para las operaciones.

`Delete` solo procesa Copilot Studio. Agent Builder, Foundry y otras plataformas se omiten. Si no queda ninguno elegible, finaliza sin pedir confirmacion de accion ni autenticar Power Platform. La validacion local del CSV y los prerrequisitos Graph siguen siendo obligatorios.

> [!IMPORTANT]
> **Delete no realiza validacion posterior automatica.** Conserva la prevalidacion del lote y la relectura inmediatamente anterior a cada DELETE. Despues del envio no consulta ese paquete, no espera cinco minutos ni muestra progreso de verificacion. Una respuesta aceptada queda como **`ACCEPTED`**, no `CONFIRMED`. Un timeout o fallo de servidor con desenlace desconocido queda como **`REQUEST_UNCERTAIN`** y provoca un error final, sin reenvio ni reconciliacion automatica. `-StopOnError` detiene tambien los siguientes envios ante ese desenlace incierto.

### 7. Consultar el catalogo desde reportes historicos

Solo para reportes historicos del anterior DELETE de Graph, puedes consultar el catalogo sin repetir la escritura:

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -Action Delete `
    -VerifyDeleteOnly `
    -DeleteReportPath '.\Results\Agent365-Delete-<fecha>-<RunId>.csv' `
    -TenantId '<GUID-del-tenant>'
```

Este modo **solo envia GET a Graph** y no verifica eliminaciones en Power Platform. Rechaza reportes nuevos de Power Platform. No requiere `-CsvPath` ni admite `-ConfirmDelete` o `-WhatIf`. Crea un reporte nuevo y conserva el original.

Antes de autenticar valida las columnas, un unico `RunId`, el tenant esperado y la accion `Delete`. Agrupa por `PackageId` y solo toma agentes con evidencia de un intento (`INTENT`, `ACCEPTED`, `REQUEST_UNCERTAIN`) o de una verificacion previa; valida sus identificadores y nombres. Excluye los que quedaron unicamente planificados, omitidos o rechazados antes del envio.

Un reporte no esta firmado y debe revisarse antes de usarlo. No demuestra por si solo que se ejecuto una eliminacion. Si el paquete aun existe, el modo verifica ID, nombre, tipo y que Graph informe una plataforma no vacia. Los nuevos reportes conservan la plataforma en `CsvPlatform`, que tambien se compara con Graph reconociendo las equivalencias documentadas de Agent Builder y Foundry. Si un mismo paquete tiene plataformas contradictorias en el reporte, se rechaza antes de autenticar. Los reportes antiguos sin esa columna siguen siendo compatibles: solo para los agentes sin plataforma registrada se omite su comparacion, se muestra una advertencia y no se asume Copilot Studio. No se reconstruye el publicador ni la identidad Entra porque los reportes no contienen esos datos. Nunca utiliza el reporte para autorizar nuevas escrituras.

### Reanudar una ejecucion interrumpida

Usa el mismo CSV sin modificar y el reporte completo de la ejecucion anterior:

```powershell
.\Invoke-Agent365FilteredAction.ps1 `
    -CsvPath '.\agentes.csv' -TenantId '<GUID-del-tenant>' `
    -Action Delete -ConfirmDelete -PowerPlatformClientId '<GUID-de-la-aplicacion>' `
    -ResumeReportPath '.\Results\Agent365-Delete-<fecha>-<RunId>.csv'
```

El script valida el SHA-256 del CSV, tenant, accion, RunId y plan completo antes de autenticar. Solo vuelve a prevalidar y procesar filas sin `INTENT` previo. Una fila con `INTENT` o `PREVIOUSLY_ATTEMPTED` se omite, aunque su resultado haya sido `ACCEPTED`, `ERROR` o incierto. Revisa manualmente cada intento en Power Platform antes de decidir cualquier nueva eliminacion. `-VerifyDeleteOnly` no comprueba estas eliminaciones. Tambien se admite reanudar `Block` y `Unblock` con un reporte de la misma accion; en esos casos revisa el estado en Graph. La reanudacion crea otro reporte y requiere las confirmaciones normales.

Los reportes anteriores a la columna `InputHash` o sin el plan completo no se pueden usar para reanudar. El hash detecta cambios del CSV, no autentica ni protege el reporte frente a manipulaciones o truncamientos despues del plan. Usa solo un reporte integro y confiable: si faltan eventos de intentos, el script podria repetir una accion. No se admite `-ResumeReportPath` con `Validate` ni `-VerifyDeleteOnly`.

## Parametros

| Parametro | Predeterminado | Descripcion |
| --- | --- | --- |
| `-CsvPath` | Obligatorio para ejecucion normal | Ruta de un archivo CSV existente; no se usa con `-VerifyDeleteOnly`. |
| `-VerifyDeleteOnly` | Desactivado | Solo para `-Action Delete`. Consulta el catalogo Graph sin escrituras; no verifica la eliminacion en Power Platform. |
| `-DeleteReportPath` | Obligatorio con `-VerifyDeleteOnly` | Reporte CSV de una eliminacion o verificacion previa, del mismo tenant. |
| `-TenantId` | Obligatorio | GUID no vacio del tenant esperado; debe coincidir con la sesion. |
| `-Action` | Obligatorio | `Validate`, `Block`, `Unblock` o `Delete`. |
| `-ReadApiVersion` | `v1.0` | Version utilizada para consultar los paquetes: `v1.0` o `beta`. Solo `-VerifyDeleteOnly` contrasta ambas versiones al verificar ausencia. |
| `-WriteApiVersion` | `beta` | Block y Unblock exigen `beta`; indicar `v1.0` detiene esas acciones antes de autenticar. Power Platform usa su propia version de API. |
| `-ConfirmDelete` | Desactivado | Obligatorio para enviar eliminaciones, incluso en simulacion; no sustituye la palabra de confirmacion ni la confirmacion de PowerShell. No se admite con `-VerifyDeleteOnly`. |
| `-PowerPlatformClientId` | Sin valor | GUID de la aplicacion con permiso delegado para Power Platform; requerido para Delete si hay agentes elegibles, incluso con `-WhatIf`. |
| `-AllowAnyInputCount` | Desactivado | Conservado por compatibilidad; sin efecto. |
| `-SkipNameValidation` | Desactivado | Omite solo la comparacion del nombre del CSV con Graph. No se admite con Delete. |
| `-StopOnError` | Desactivado | Detiene los siguientes envios ante un error o un DELETE con desenlace incierto, sin verificar las solicitudes ya enviadas. Para `Block` y `Unblock`, tambien detiene los siguientes cambios ante un estado no confirmado. Un error de prevalidacion siempre impide iniciar cambios. Un fallo de auditoria siempre detiene el script. |
| `-ResumeReportPath` | Sin reanudacion | Reporte completo previo de la misma accion y tenant, generado con el mismo CSV; excluye los intentos previos. |
| `-BatchSize` | `50` | Numero de agentes por bloque de procesamiento o verificacion, de `1` a `10000`; no usa Graph `$batch`. |
| `-BatchPauseSeconds` | `5` | Pausa entre bloques, de `0` a `3600` segundos; `0` la desactiva. |
| `-RequestIntervalSeconds` | `1` | Espera antes de cada solicitud Graph o Delete de Power Platform, de `0` a `60` segundos; `0` la desactiva. No es una cuota oficial ni una garantia contra throttling. |
| `-VerificationTimeoutSeconds` | `300` | Tiempo base por bloque de `VerifyDeleteOnly`, de `30` a `86400` segundos, mas `6 * agentes del bloque * RequestIntervalSeconds`. No controla Block, Unblock ni Delete normal. |
| `-ReportFolder` | `Results` junto al script | Se crea automaticamente con sus directorios padres. Una ruta relativa indicada explicitamente se resuelve respecto de la ubicacion actual de PowerShell. |
| `-WhatIf` | Desactivado | Simula las mutaciones mediante `ShouldProcess`. |
| `-Confirm` | Segun PowerShell | Controla las confirmaciones de `ShouldProcess`. `-Confirm:$false` no omite la palabra exigida para eliminar. |

## API utilizada

El script utiliza Microsoft Graph para consultas y cambios de disponibilidad:

| Accion | Metodo | Ruta |
| --- | --- | --- |
| Consulta previa y `Validate` | `GET` | `/{ReadApiVersion}/copilot/admin/catalog/packages/{Title ID}` |
| `Block` | `POST` | `/{WriteApiVersion}/copilot/admin/catalog/packages/{Title ID}/block` |
| `Unblock` | `POST` | `/{WriteApiVersion}/copilot/admin/catalog/packages/{Title ID}/unblock` |

Para `Delete` de Copilot Studio utiliza Power Platform API:

`DELETE https://api.powerplatform.com/copilotstudio/environments/{EnvironmentId}/bots/{BotId}/api/botAdminOperations?api-version=1`

La guia de eliminacion documenta `api-version=1` y HTTP 204; la referencia REST muestra `2024-10-01` y HTTP 200. Confirma la disponibilidad en un entorno de prueba antes de usarlo. Un HTTP 504 puede indicar que la eliminacion sigue en segundo plano: no repitas el envio sin comprobar primero el estado.

Block y Unblock dependen de Graph beta y su contrato puede cambiar. Su uso en aplicaciones de produccion no esta soportado segun la documentacion de la API beta. La lectura usa Graph v1.0 de forma predeterminada y Delete usa Power Platform, no Graph beta. Verifica la disponibilidad y los permisos aplicables antes de ejecutar cambios.

Antes de invocar el SDK, se valida que la URI absoluta corresponda al catalogo de `graph.microsoft.com` mediante HTTPS. Al SDK se le proporciona solamente la ruta relativa, como `/v1.0/copilot/admin/catalog/packages/{id}`, para conservar su entorno de autenticacion.

Referencias oficiales:

- [Obtener detalles y permisos de lectura](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/copilotpackagedetail-get).
- [Propiedades del paquete e isBlocked](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/resources/copilotpackage).
- [Block](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/copilotpackage-block) y [Unblock](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/copilotpackage-unblock).
- [Indice actual de operaciones](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/admin-settings/package/overview).
- [Eliminar agentes de Copilot Studio por API](https://learn.microsoft.com/en-us/microsoft-copilot-studio/admin-api-delete) y [referencia REST](https://learn.microsoft.com/en-us/rest/api/power-platform/copilotstudio/bots/delete-copilot-agent).
- [Inventario de agentes de Copilot Studio](https://learn.microsoft.com/en-us/microsoft-copilot-studio/admin-agent-inventory).
- [Eliminar agentes desde el centro de administracion](https://learn.microsoft.com/en-us/microsoft-agent-365/admin/agent-actions#delete-agents): es un flujo distinto y documenta eliminacion recuperable durante 30 dias.

## Reportes y manejo de errores

El script crea `Agent365-{Action}-{yyyyMMdd-HHmmss}-{RunId}.csv` antes de consultar los paquetes. La ruta incluye un GUID para evitar colisiones. Persiste eventos durante la ejecucion y muestra el ultimo evento de cada paquete como resumen.

### Inventarios separados por comando y resultado

Ademas de la auditoria incremental, `Validate`, `Block` y `Delete` desde CSV generan dos inventarios al finalizar, en la misma carpeta. El nombre incluye el comando, fecha y RunId de esa ejecucion:

| Comando | Primer inventario | Segundo inventario |
| --- | --- | --- |
| `Validate` | `Agent365-Validate-<fecha>-<RunId>-Validados.csv`: `VALID` y `VALID_WITH_WARNINGS`. | `...-NoValidados.csv`: los demas resultados. |
| `Block` | `Agent365-Block-<fecha>-<RunId>-Confirmados.csv`: `CONFIRMED` y `NO_CHANGE` (ya estaba bloqueado; no se modifico). | `...-NoConfirmados.csv`: errores, estados inciertos, omitidos, rechazados y pendientes. |
| `Delete` | `Agent365-Delete-<fecha>-<RunId>-Aceptados.csv`: `ACCEPTED`, solicitudes aceptadas por Power Platform. | `...-NoAceptados.csv`: errores, resultados inciertos, omitidos, rechazados y pendientes. No significa que todos hayan sido rechazados por el servicio. |
| `Block -WhatIf` / `Delete -WhatIf` | `Agent365-<Block o Delete>-<fecha>-<RunId>-Simulados.csv`: `WHATIF`, sin escrituras. | `...-NoSimulados.csv`: los demas resultados. |

Cada agente aparece en uno solo de los dos archivos, conservando las columnas del inventario de entrada. En `Block` y `Delete` se agregan `ActionCommand`, `ActionResult`, `ActionReason` y `ActionRunId`; las columnas `Validation*` de un inventario validado se conservan. Si ya hay columnas `Action*` con esos nombres, se actualizan para la accion actual. Los reportes de `Validate` mantienen sus columnas `ValidationResult`, `ValidationReason` y `ValidationRunId`.

Los inventarios incluyen motivos de errores y omisiones, y se generan tambien al terminar con errores de prevalidacion o detener el procesamiento. Las entradas sin resultado final quedan como `NOT_PROCESSED`; `INTENT` sin desenlace sigue siendo incierto. Conservan encabezados aunque un grupo quede vacio. La consola muestra las rutas y cantidades. Un error de escritura se informa explicitamente; la auditoria incremental disponible se conserva.

No se generan estos inventarios si falla la validacion local o la autenticacion inicial antes de crear la auditoria, ni se garantizan ante una terminacion forzada. `Unblock` y `Delete -VerifyDeleteOnly` conservan solo su reporte incremental. No uses `NoAceptados` ni `NoConfirmados` para reintentar automaticamente: revisa los resultados inciertos y el estado del servicio antes de repetir una accion.

### Auditoria incremental

La consola indica la cantidad de agentes leidos del CSV, el avance de prevalidacion y de ejecucion (`agente N de total`), y el modo. El resumen final cuenta agentes unicos por su ultimo resultado, no solicitudes HTTP ni filas del reporte. `ACCEPTED` de Delete indica HTTP 204 segun la guia, sin verificacion independiente. `CONFIRMED` en `-VerifyDeleteOnly` historico solo indica ausencia observada del catalogo Graph.

Al finalizar `Validate` y `Block`, incluso con errores durante el procesamiento, aparece una tabla adicional `Concepto / Agentes`. En `Validate` muestra los validados, cuantos estan no bloqueados (disponibles para intentar Block), cuantos ya estan bloqueados y cuantos validados tienen advertencias; estos conteos son subconjuntos, no deben sumarse. Solo usa estados comprobados en Graph, no el estado del CSV. Estar disponible no garantiza autorizacion para bloquear; un error de prevalidacion impide cambios en todo el lote. En `Block` distingue bloqueos confirmados, agentes ya bloqueados, simulaciones y resultados sin confirmar. Ambas tablas incluyen omisiones, errores y agentes no procesados cuando existan. No requieren solicitudes adicionales a las APIs y no aparecen si la ejecucion falla antes de crear la auditoria.

Las tablas de consola usan un ancho maximo de 80 caracteres y ajustan los textos largos en varias lineas, sin recortarlos. La entrada muestra agente e ID; el plan agrega el estado. El resumen final muestra solo `Agente` (nombre e ID en lineas separadas), `Resultado` y `HTTP`. Si Graph no devolvio un nombre validado, se muestra el del CSV. Los mensajes completos de `ERROR`, `UNCONFIRMED` y `REQUEST_UNCERTAIN` aparecen debajo de la tabla, con ID y fase. Los campos omitidos de la consola siguen disponibles en el reporte CSV.

El reporte contiene varias filas por paquete, con las fases `PLAN`, `PRECHECK`, `EXECUTE` y `VERIFY`:

`TimestampUTC`, `RunId`, `TenantId`, `Account`, `InputHash`, `ResumeReport`, `ReadApiVersion`, `WriteApiVersion`, `PackageId`, `CsvName`, `GraphName`, `PreviousStatus`, `CurrentStatus`, `Action`, `Phase`, `Result`, `HttpStatus`, `RequestId`, `ClientRequestId` y `Message`.

Solo los reportes de `Delete` agregan `ApiVersion`, `VerificationAttempt`, `VerificationRound`, `Consecutive404`, `SourceReport`, `CsvPlatform`, `DeleteBackend`, `EnvironmentId`, `BotId` y `EntraAgentId`. Protege estos identificadores. En la verificacion historica, `Consecutive404` cuenta rondas completas con ausencia en ambas versiones de Graph.

En Delete normal no se generan eventos `VERIFY`; las columnas de verificacion se conservan por compatibilidad con reportes anteriores y con `-VerifyDeleteOnly`.

| Resultado | Significado |
| --- | --- |
| `PLANNED` | Entrada registrada antes de la prevalidacion. |
| `VALID` | Validacion de solo lectura completada. |
| `VALID_WITH_WARNINGS` | Paquete y estado validados, pero Graph no informo la identidad Entra indicada en el CSV. No bloquea por si solo las acciones. |
| `PRECHECK_OK` | Paquete validado para el plan; no significa que se haya modificado. |
| `SKIPPED_PLATFORM` | Plataforma fuera del alcance de la accion. Delete omite tambien Agent Builder. No se consulta ni modifica ese agente. |
| `SKIPPED_IDENTITY` | Delete: faltan identificadores, son invalidos o corresponden a destinos duplicados. No se consulta ni elimina ese agente. |
| `IDENTITY_WARNING` | Advertencia persistida antes de una posible escritura porque no pudo corroborarse la identidad Entra. Los demas controles siguen activos. |
| `NOT_PROCESSED` | No se intento el cambio por cancelacion del lote o interrupcion previa. |
| `PREVIOUSLY_ATTEMPTED` | Omitido en reanudacion por un intento anterior; requiere revision manual. |
| `INTENT` | Intencion persistida antes de enviar una escritura. Sin eventos posteriores, el resultado es desconocido. |
| `ACCEPTED` | El servicio acepto la solicitud; revisa el estado antes de repetirla. |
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
- Las lecturas HTTP 429, 500, 502, 503 y 504 permiten hasta tres reintentos adicionales, con espera exponencial y respeto de `Retry-After`. Si la espera supera 30 segundos o se agotan los reintentos, se detienen las solicitudes restantes; respeta el tiempo indicado antes de reanudar.
- Las escrituras nunca se reintentan automaticamente, ni siquiera ante HTTP 429. Un timeout o determinados fallos de servidor activan verificacion solo para Block/Unblock. En Delete se informa desenlace desconocido, sin consultas posteriores.
- Ante HTTP 429 de escritura se detiene el resto de la ejecucion. Para Graph, si la espera calculada es de hasta 30 segundos, se espera antes de terminar; si es mayor, se indica el tiempo. Para Power Platform se informa `Retry-After` cuando esta disponible, sin reintentar.
- Para evitar reintentos duplicados, se configuran los reintentos del SDK en cero y su timeout en 60 segundos una sola vez antes del procesamiento, solo si hace falta. No se reconfigura el cliente por solicitud. La configuracion previa se restaura en `finally` si se cambio.
- La verificacion de `Block` y `Unblock` realiza hasta cinco consultas separadas por dos segundos por agente.
- `Delete` envia las eliminaciones secuencialmente, manteniendo los controles y confirmaciones previos de cada paquete. Finaliza sin consultas posteriores, espera de propagacion ni barra de verificacion. Con `-StopOnError`, un error o desenlace incierto detiene los envios restantes; los anteriores no se verifican ni se revierten.
- Solo `-VerifyDeleteOnly` verifica en bloques, con rondas separadas por cinco segundos y barra `Write-Progress`. Cada bloque dispone de `VerificationTimeoutSeconds` segundos base mas tiempo para las seis consultas minimas por agente, segun el intervalo configurado. El plazo se comprueba antes de cada consulta; la pausa de frecuencia, los reintentos o una solicitud en curso pueden excederlo.
- Cada ronda de `-VerifyDeleteOnly` consulta el mismo `PackageId` en `v1.0` y `beta`. Tres rondas consecutivas con HTTP 404 en ambas versiones producen `CONFIRMED`. Un HTTP 200 reinicia el contador; una discrepancia se audita y sigue pendiente. Los errores de consulta o identidad terminan la verificacion de ese agente como `UNCONFIRMED`. No se consulta el listado completo del catalogo.
- Un `DELETE` con HTTP 204 finaliza como `ACCEPTED`, sin verificacion independiente. Una respuesta 200, 202, 504 u otro resultado incierto se registra como `REQUEST_UNCERTAIN`; comprueba Power Platform antes de repetir. La verificacion historica de Graph no corrobora estas eliminaciones.
- El lote no es una transaccion. La prevalidacion evita problemas detectables de antemano, pero un fallo posterior puede dejar cambios parciales. No hay rollback automatico.
- Las pausas son limites locales conservadores, no cuotas oficiales: otras ejecuciones o aplicaciones comparten capacidad y aun puede ocurrir throttling. No garantizan que todas las acciones se completen.
- La relectura previa reduce el riesgo de cambios concurrentes; no proporciona un bloqueo o una actualizacion condicional atomica.
- Protege el reporte: contiene nombres e identificadores de agentes y del tenant. No es un registro firmado ni resistente a manipulaciones.

## Pruebas aisladas

Ejecuta desde esta carpeta:

```powershell
.\tests\Invoke-Agent365FilteredAction.Tests.ps1
.\tests\Invoke-Agent365FilteredAction.PowerPlatform.Tests.ps1
```

Las suites usan funciones simuladas para Graph y autenticacion, respuestas HTTP locales y reportes temporales que eliminan al finalizar. No requieren Pester ni realizan llamadas reales a los servicios. Cubren tenant, permisos, prevalidacion completa, identidad incompleta, simulacion, auditoria, reintentos, cambios concurrentes, verificacion posterior de Graph, contratos de Delete Power Platform y conteos de las tablas resumen de Validate y Block. No sustituyen las pruebas de integracion en no produccion.

Para comprobar ademas la compatibilidad con el SDK instalado:

```powershell
.\tests\Invoke-Agent365FilteredAction.Sdk.Tests.ps1
```

Esta suite adicional requiere `Microsoft.Graph.Authentication` y ejecuta sus comandos reales con un transporte HTTP en memoria y un contexto sintetico, sin tokens ni autenticacion real. Comprueba que las solicitudes no alteren el entorno `Global`, que se restaure la configuracion HTTP y que se rechacen destinos no permitidos. Restaura el estado previo del SDK al finalizar. No verifica la cache de credenciales, la ausencia de ventanas de autenticacion, los permisos efectivos ni la eliminacion real de agentes.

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

