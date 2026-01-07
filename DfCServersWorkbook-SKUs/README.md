# Microsoft Defender for Servers - Resource Level Configuration Workbook

## Overview

This Azure Workbook provides a comprehensive view of Microsoft Defender for Servers pricing configuration at the resource level across your Azure environment. It inventories Virtual Machines, VM Scale Sets, and Arc-enabled servers, showing their Defender for Servers plan configuration (Plan 1, Plan 2, or Off) and whether the configuration is explicitly set at the resource level or inherited from the subscription.

## Features

### 📊 Interactive Dashboard
- **Subscription Filter**: Select one or multiple subscriptions to analyze
- **Resource Group Filter**: Dynamically populated based on selected subscriptions
- **Resource Type Filter**: Filter by VMs, VM Scale Sets, or Arc-enabled servers

### 📋 Resource Inventory Table
Displays detailed information for each compute resource:
- **Resource Name**: Clickable link to the resource in Azure Portal
- **Resource Type**: Virtual Machine, VM Scale Set, or Arc-enabled Server
- **Resource Group**: Resource group name
- **Subscription ID**: Azure subscription identifier
- **Location**: Azure region
- **Defender Plan**: Plan 1 (P1), Plan 2 (P2), Off (Free), or Not Configured
- **Pricing Tier**: Standard or Free
- **Sub-Plan**: P1 or P2 designation
- **Explicit Config**: Indicates if configuration is set at resource level or inherited from subscription
- **Tags**: Resource tags (expandable)
- **Resource ID**: Full Azure resource identifier

### 📈 Summary Visualizations
- **Pie Chart**: Distribution of resources by Defender plan
- **Bar Chart**: Count of resources by type

### 🎨 Visual Indicators
- ✅ **Plan 2 (P2)**: Green icon - Full protection with advanced threat detection
- ℹ️ **Plan 1 (P1)**: Blue icon - Standard protection
- ❌ **Off (Free)**: Red icon - Defender for Servers disabled
- ⚠️ **Not Configured**: Orange icon - No configuration at resource level

### 📤 Export Capability
- Export table data to Excel for offline analysis and reporting

## Prerequisites

- **Azure Subscription**: Access to at least one Azure subscription
- **Permissions**: Reader role on subscriptions to query Azure Resource Graph
- **Microsoft Defender for Cloud**: At least one subscription with Defender for Servers enabled (to see pricing data)

## Installation

### Step 1: Access Azure Workbooks
1. Navigate to **Azure Portal** (https://portal.azure.com)
2. Go to **Monitor** → **Workbooks**
3. Click **+ New**

### Step 2: Import the Workbook
1. In the new workbook, click the **Advanced Editor** icon `</>` in the toolbar
2. Open the [DefenderForServers-ResourceLevel-Workbook.json](DefenderForServers-ResourceLevel-Workbook.json) file
3. Copy the entire JSON content
4. Paste it into the Advanced Editor, replacing all existing content
5. Click **Apply**
6. Click **Done Editing**

### Step 3: Save the Workbook
1. Click **Save** (💾 icon)
2. Provide a **Title**: e.g., "Defender for Servers - Resource Level Configuration"
3. Select a **Subscription** for storing the workbook
4. Select or create a **Resource Group**
5. Choose a **Location**
6. Click **Apply**

## Usage

### Basic Workflow

1. **Select Subscriptions**: Choose one or more subscriptions to analyze (default: All)
2. **Filter Resource Groups** (optional): Narrow down to specific resource groups
3. **View Results**: Review the resource inventory table
4. **Analyze Distribution**: Check the summary charts for overview
5. **Export Data** (optional): Export to Excel for reporting

### Understanding the Results

#### Explicit Configuration Field
- **Yes (Resource)**: The resource has its own pricing configuration that overrides the subscription-level setting
- **No (Subscription)**: The resource inherits the pricing configuration from the subscription level
- **Not Configured**: No pricing configuration found at any level

#### Defender Plan Classifications
- **Plan 2 (P2)**: `Standard` pricing tier with `P2` subplan - Includes advanced threat protection, vulnerability assessment, and more
- **Plan 1 (P1)**: `Standard` pricing tier with `P1` or no subplan - Basic server protection features
- **Off (Free)**: `Free` pricing tier - Defender for Servers is explicitly disabled
- **Not Configured**: No pricing configuration exists

### Common Scenarios

#### Scenario 1: Identify Resources with Explicit Overrides
Filter the **Explicit Config** column to "Yes (Resource)" to find resources that have been individually configured.

#### Scenario 2: Audit Subscription-Level Coverage
Filter by **Explicit Config** = "No (Subscription)" to see which resources inherit subscription settings.

#### Scenario 3: Find Unprotected Resources
Filter **Defender Plan** to "Off (Free)" or "Not Configured" to identify resources without protection.

#### Scenario 4: Plan Upgrade Candidates
Identify resources on Plan 1 that might benefit from upgrading to Plan 2.

## Technical Details

### Data Sources
The workbook queries two main data sources via Azure Resource Graph:

1. **Resources table**: Enumerates compute resources
   - `microsoft.compute/virtualmachines`
   - `microsoft.compute/virtualmachinescalesets`
   - `microsoft.hybridcompute/machines`

2. **SecurityResources table**: Retrieves Defender for Cloud pricing configurations
   - Subscription-level pricing: `/subscriptions/{subscriptionId}/providers/Microsoft.Security/pricings/VirtualMachines`
   - Resource-level pricing: `/subscriptions/{subscriptionId}/resourceGroups/{rgName}/providers/{resourceType}/{resourceName}/providers/Microsoft.Security/pricings/VirtualMachines`

### Query Logic

The workbook implements a two-tier pricing resolution:

1. **Subscription-Level Configuration**: Default pricing inherited by all resources
2. **Resource-Level Configuration**: Explicit overrides for individual resources

**Resolution Priority**: Resource-level configuration takes precedence over subscription-level configuration.

### Comparison with PowerShell Script

This workbook provides the same core functionality as the companion PowerShell script ([ReadSubLevelDfCServersPlans-intAuth.ps1](../ReadSubLevelDfCServersPlans-intAuth/ReadSubLevelDfCServersPlans-intAuth.ps1)) with these advantages:

| Feature | Workbook | PowerShell Script |
|---------|----------|-------------------|
| **Interactive Filtering** | ✅ Real-time | ❌ Requires re-run |
| **Multi-Subscription** | ✅ Parallel query | ⚠️ Sequential |
| **Visual Charts** | ✅ Built-in | ❌ Not available |
| **Authentication** | ✅ Portal SSO | ⚠️ Device code flow |
| **Export** | ✅ Excel export | ✅ CSV export |
| **Scheduling** | ❌ Not supported | ✅ Can be automated |
| **Offline Analysis** | ❌ Requires portal | ✅ Local execution |

**Recommendation**: Use the workbook for interactive analysis and reporting. Use the PowerShell script for automation, scripting, and offline scenarios.

## Limitations and Known Issues

### Azure Resource Graph Limitations
- **Query Timeout**: Complex queries may timeout on large tenants (>10,000 resources)
- **Pagination**: Results are limited by Azure Resource Graph pagination limits
- **Refresh Delay**: Changes to pricing configuration may take 5-10 minutes to reflect in Azure Resource Graph

### Workbook Limitations
- **No Write Operations**: The workbook is read-only and cannot modify pricing configurations
- **Table Reference Limit**: Consolidated queries to avoid Azure Resource Graph table reference limits

## Troubleshooting

### No Resources Displayed
- **Check Permissions**: Ensure you have Reader role on the selected subscriptions
- **Verify Resource Existence**: Confirm VMs/Arc servers exist in the selected scope
- **Resource Group Filter**: Ensure "All" is selected if you expect to see all resources

### Pricing Information Not Showing
- **Defender for Cloud Enablement**: Verify Defender for Servers is enabled at subscription level
- **Azure Resource Graph Sync**: Wait 5-10 minutes after enabling Defender for data to sync
- **API Permissions**: Ensure `Microsoft.Security/pricings` read access

### Performance Issues
- **Narrow Scope**: Select specific subscriptions/resource groups instead of "All"
- **Refresh Timeout**: If query times out, filter to fewer subscriptions

## Updates and Maintenance

### Refresh Frequency
- The workbook queries live data from Azure Resource Graph
- Click **Refresh** button to get the latest data
- Consider the 5-10 minute Azure Resource Graph sync delay after configuration changes

### Version History
- **v1.0** (January 2026): Initial release with resource-level pricing inventory

## Support and Feedback

For issues, questions, or feedback:
1. Check the [Troubleshooting](#troubleshooting) section
2. Review [Azure Resource Graph documentation](https://learn.microsoft.com/azure/governance/resource-graph/)
3. Consult [Microsoft Defender for Cloud documentation](https://learn.microsoft.com/azure/defender-for-cloud/)

## Related Resources

- **PowerShell Script**: [ReadSubLevelDfCServersPlans-intAuth.ps1](../ReadSubLevelDfCServersPlans-intAuth/ReadSubLevelDfCServersPlans-intAuth.ps1)
- **Microsoft Defender for Cloud Pricing**: [Pricing Page](https://azure.microsoft.com/pricing/details/defender-for-cloud/)
- **Resource-Level Pricing Documentation**: [Configure Defender for Servers at resource level](https://learn.microsoft.com/azure/defender-for-cloud/plan-defender-for-servers-select-plan)

## License

This workbook is provided as-is for use with Microsoft Azure and Microsoft Defender for Cloud. Refer to your Azure subscription terms for licensing information.

---

**Created**: January 2026  
**Last Updated**: January 2026  
**Version**: 1.0
