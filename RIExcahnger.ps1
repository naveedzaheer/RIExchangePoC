#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Exchange Azure reservations listed by ID in a CSV file.
.DESCRIPTION
    Validates the CSV, numbers data records from 1, and processes each exchange
    sequentially. Requires EXCHANGE approval once for the selected batch before
    processing. Displays each quote without further approval prompts.
    Retrieves settings with Get-AzReservation and preserves the purchase settings,
    changing only DisplayName by appending -MACC2027.
    Timestamped activity, quotes, results, and errors are recorded in a transcript.
    An error stops the batch; no exchanges are automatically retried.
.PARAMETER FileName
    CSV path. Required columns: ReservationOrderId, ReservationId.
    Other columns are ignored. Each row represents one independent exchange.
.PARAMETER StartFromRowId
    Inclusive minimum data record number to process (1-based, excluding headers).
    Records are processed in CSV order. A CSV RowId column is ignored. Defaults to 1.
.PARAMETER NumberOfRecords
    Maximum number of matching rows to process. Defaults to all matching rows.
    Fewer rows are processed if the file ends before this limit.
.PARAMETER LogFile
    Transcript path. Defaults to a timestamped log beside this script.
    An existing log is appended to. Its parent directory must already exist.
.PARAMETER Mock
    When true, simulates all Azure commands without loading Az modules or
    connecting to Azure. Validation, approval prompts, and logging still run.
    Defaults to false, which runs the actual Azure commands.
.EXAMPLE
    .\RIExcahnger.ps1 -FileName .\reservations.csv -StartFromRowId 101 -NumberOfRecords 10
    Processes up to 10 data records starting at record 101, prompting once for the batch.
.EXAMPLE
    .\RIExcahnger.ps1 -FileName .\reservations.csv -LogFile .\exchange.log
    Processes all rows and records the session in exchange.log.
.EXAMPLE
    .\RIExcahnger.ps1 -FileName .\RIExchange.sample.csv -Mock $true -NumberOfRecords 2
    Simulates two exchanges without contacting Azure. Still prompts for approval.
.NOTES
    Requires PowerShell 7+. Live mode also requires Az.Accounts,
    Az.Reservations, and Azure permissions to exchange the reservations and
    purchase replacements. Mock quotes do not represent prices or eligibility.
    RIExchange.sample.csv contains 1,000 synthetic records, NOT real Azure IDs.
    Replace sample values with verified data before use. SKU availability,
    exchange eligibility, and financial constraints are validated by Azure.
    Scope, billing, term, quantity, renewal, resource type, SKU, region, and
    applicable resource-specific purchase settings are copied from Azure.
    This performs an exchange, not an in-place rename; Azure determines the
    replacement's pricing, eligibility, and new term dates.
    Declining approval skips the entire batch. Before restarting a batch,
    review the log AND Azure state, especially after submission errors. RowId
    selection is not a checkpoint and does not prevent duplicate submissions.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$FileName,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, [int]::MaxValue)]
    [int]$StartFromRowId = 1,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, [int]::MaxValue)]
    [int]$NumberOfRecords = [int]::MaxValue,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$LogFile = (Join-Path $PSScriptRoot "RIExchange-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff').log"),

    [Parameter(Mandatory = $false)]
    [bool]$Mock = $false
)

$ErrorActionPreference = 'Stop'

#region Functions
function Write-ExchangeTrace {
    <#
    .SYNOPSIS
        Writes a timestamped activity message to the console and transcript.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [string]$RowId = '-'
    )

    if ($Mock) {
        $Message = "[MOCK] $Message"
    }
    Write-Host "[$(Get-Date -Format 'o')] [RowId=$RowId] $Message"
}
#endregion Functions

#region Main Execution
if ($MyInvocation.InvocationName -ne '.') {
    $TranscriptStarted = $false
    $CurrentRowId = '-'
    $Attempted = 0
    $Succeeded = 0
    $Skipped = 0
    $Failed = $false

    try {
        # Do not let a log path overwrite the input CSV.
        $CsvFullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($FileName)
        $LogFullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogFile)
        if ($CsvFullPath -eq $LogFullPath) {
            throw 'LogFile must not be the input CSV file.'
        }

        Start-Transcript -LiteralPath $LogFullPath -Append | Out-Null
        $TranscriptStarted = $true
        Write-ExchangeTrace "Starting batch. Mock=$Mock; CSV='$CsvFullPath'; StartFromRowId=$StartFromRowId; NumberOfRecords=$NumberOfRecords; Log='$LogFullPath'."

        if (-not (Test-Path -LiteralPath $CsvFullPath -PathType Leaf)) {
            throw "CSV file not found: $CsvFullPath"
        }

        $Rows = @(Import-Csv -LiteralPath $CsvFullPath)
        if ($Rows.Count -eq 0) {
            throw 'The CSV contains no data records.'
        }

        $RequiredColumns = @('ReservationOrderId', 'ReservationId')
        foreach ($Column in $RequiredColumns) {
            if ($Column -notin $Rows[0].PSObject.Properties.Name) {
                throw "Required CSV column is missing: $Column"
            }
        }

        $Rows = @(
            for ($Index = 0; $Index -lt $Rows.Count; $Index++) {
                [pscustomobject]@{
                    RowId = $Index + 1
                    ReservationOrderId = $Rows[$Index].ReservationOrderId
                    ReservationId = $Rows[$Index].ReservationId
                }
            }
        )

        $SelectedRows = @(
            $Rows |
                Where-Object { $_.RowId -ge $StartFromRowId } |
                Sort-Object -Property RowId |
                Select-Object -First $NumberOfRecords
        )

        # Validate the entire selected batch before authenticating or submitting anything.
        foreach ($Row in $SelectedRows) {
            $CurrentRowId = [string]$Row.RowId
            foreach ($Column in $RequiredColumns) {
                if ([string]::IsNullOrWhiteSpace([string]$Row.$Column)) {
                    throw "Column '$Column' must not be blank."
                }
            }
            foreach ($Column in $RequiredColumns) {
                $ParsedGuid = [guid]::Empty
                if (-not [guid]::TryParse($Row.$Column, [ref]$ParsedGuid) -or $ParsedGuid -eq [guid]::Empty) {
                    throw "Column '$Column' must contain a non-empty GUID."
                }
            }
        }

        $CurrentRowId = '-'
        Write-ExchangeTrace "Loaded $($Rows.Count) records; selected $($SelectedRows.Count) records."
        if ($SelectedRows.Count -gt 0) {
            Write-ExchangeTrace "Batch contains $($SelectedRows.Count) reservations, RowId=$($SelectedRows[0].RowId) through RowId=$($SelectedRows[-1].RowId). Approval covers all selected exchanges; quotes will be displayed and submitted without further approval."
            $ApprovalPrompt = 'Type EXCHANGE to execute the entire selected batch'
            if ($Mock) {
                $ApprovalPrompt = '[MOCK] Type EXCHANGE to simulate the entire selected batch'
            }
            $Approval = Read-Host $ApprovalPrompt
            if ($Approval -cne 'EXCHANGE') {
                $Skipped = $SelectedRows.Count
                Write-ExchangeTrace 'Batch cancelled by user. No exchanges submitted.'
                $SelectedRows = @()
            }
        }

        if ($SelectedRows.Count -gt 0) {
            if ($Mock) {
                Write-ExchangeTrace 'Simulating Connect-AzAccount. No Azure commands will run; quotes and results are synthetic.'
            }
            else {
                Import-Module Az.Accounts -ErrorAction Stop
                Import-Module Az.Reservations -ErrorAction Stop
                Write-ExchangeTrace 'Connecting to Azure.'
                Connect-AzAccount -Scope Process -ErrorAction Stop | Out-Null
            }
        }
        else {
            Write-ExchangeTrace 'No rows to process. No Azure calls will be made.'
        }

        foreach ($Row in $SelectedRows) {
            $CurrentRowId = [string]$Row.RowId
            $Attempted++
            $OldReservationResourceId = "/providers/Microsoft.Capacity/reservationOrders/$($Row.ReservationOrderId)/reservations/$($Row.ReservationId)"
            Write-ExchangeTrace -RowId $CurrentRowId -Message "Getting reservation $OldReservationResourceId."
            if ($Mock) {
                Write-ExchangeTrace -RowId $CurrentRowId -Message 'Simulating Get-AzReservation with synthetic purchase settings.'
                $Reservation = [pscustomobject]@{
                    AppliedScopeType = 'Shared'
                    BillingPlan = 'Upfront'
                    BillingScopeId = '/subscriptions/11111111-1111-4111-8111-000000000001'
                    Term = 'P1Y'
                    Quantity = 1
                    Renew = $false
                    ReservedResourceType = 'VirtualMachines'
                    DisplayName = "MOCK-$($Row.ReservationId)"
                    Location = 'eastus'
                    SkuName = 'Standard_D8s_v5'
                    InstanceFlexibility = 'On'
                }
            }
            else {
                $ReservationResults = @(
                    Get-AzReservation -ReservationOrderId $Row.ReservationOrderId `
                        -ReservationId $Row.ReservationId -ErrorAction Stop
                )
                if ($ReservationResults.Count -ne 1 -or $null -eq $ReservationResults[0]) {
                    throw 'Get-AzReservation must return exactly one reservation.'
                }
                $Reservation = $ReservationResults[0]
            }

            foreach ($Property in @(
                'AppliedScopeType', 'BillingPlan', 'BillingScopeId', 'Term',
                'ReservedResourceType', 'DisplayName', 'Location', 'SkuName'
            )) {
                if ([string]::IsNullOrWhiteSpace([string]$Reservation.$Property)) {
                    throw "Reservation is missing required property '$Property'. No exchange submitted."
                }
            }
            $Quantity = 0
            if (-not [int]::TryParse([string]$Reservation.Quantity, [ref]$Quantity) -or $Quantity -lt 1) {
                throw 'Reservation Quantity must be a positive integer.'
            }
            if ($Reservation.Renew -isnot [bool]) {
                throw 'Reservation Renew must be a Boolean.'
            }

            $PurchaseProperties = @{
                AppliedScopeType = [string]$Reservation.AppliedScopeType
                BillingPlan = [string]$Reservation.BillingPlan
                BillingScopeId = $Reservation.BillingScopeId
                DisplayName = "$($Reservation.DisplayName)-MACC2027"
                Term = [string]$Reservation.Term
                Quantity = $Quantity
                ReservedResourceType = [string]$Reservation.ReservedResourceType
                Renew = $Reservation.Renew
            }
            # Az models flatten scope properties and instance flexibility.
            foreach ($Property in @(
                'AppliedScopePropertyDisplayName', 'AppliedScopePropertyManagementGroupId',
                'AppliedScopePropertyResourceGroupId', 'AppliedScopePropertySubscriptionId',
                'AppliedScopePropertyTenantId', 'AppliedScopes', 'InstanceFlexibility',
                'ReviewDateTime'
            )) {
                if ($null -ne $Reservation.$Property -and
                    -not [string]::IsNullOrWhiteSpace([string]$Reservation.$Property)) {
                    $PurchaseProperties[$Property] = $Reservation.$Property
                }
            }
            if ($Reservation.AppliedScopeType -eq 'Single' -and
                -not $PurchaseProperties.AppliedScopePropertySubscriptionId -and
                -not $PurchaseProperties.AppliedScopePropertyResourceGroupId -and
                -not $PurchaseProperties.AppliedScopes) {
                throw 'Single-scope reservation is missing its applied scope identifiers.'
            }
            if ($Reservation.AppliedScopeType -eq 'ManagementGroup' -and
                (-not $PurchaseProperties.AppliedScopePropertyManagementGroupId -or
                 -not $PurchaseProperties.AppliedScopePropertyTenantId)) {
                throw 'Management-group reservation is missing its management group or tenant ID.'
            }

            $ReservationsToExchange = @(
                @{
                    ReservationId = $OldReservationResourceId
                    Quantity = $Quantity
                }
            )
            $ReservationsToPurchase = @(
                @{
                    Location = $Reservation.Location
                    Sku = $Reservation.SkuName
                } + $PurchaseProperties
            )

            Write-ExchangeTrace -RowId $CurrentRowId -Message "Existing reservation=$OldReservationResourceId; quantity=$Quantity."
            Write-ExchangeTrace -RowId $CurrentRowId -Message 'Replacement purchase settings (only DisplayName changed):'
            $ReservationsToPurchase | ConvertTo-Json -Depth 10 | Out-Host
            Write-ExchangeTrace -RowId $CurrentRowId -Message 'Calculating reservation exchange.'
            if ($Mock) {
                Write-ExchangeTrace -RowId $CurrentRowId -Message 'Simulating Invoke-AzReservationCalculateExchange. No pricing or eligibility checks performed.'
                $Quote = [pscustomobject]@{
                    Status = 'Succeeded'
                    SessionId = "MOCK-$([guid]::NewGuid())"
                    Mock = $true
                    ReservationsToExchange = $ReservationsToExchange
                    ReservationsToPurchase = $ReservationsToPurchase
                }
            }
            else {
                $Quote = Invoke-AzReservationCalculateExchange `
                    -ReservationsToExchange $ReservationsToExchange `
                    -ReservationsToPurchase $ReservationsToPurchase `
                    -ErrorAction Stop
            }

            $Quote | Format-List * | Out-Host
            if ($Quote.Status -ne 'Succeeded') {
                throw "Exchange calculation did not succeed. Status: $($Quote.Status)"
            }
            if ([string]::IsNullOrWhiteSpace($Quote.SessionId)) {
                throw 'No exchange session ID was returned.'
            }

            Write-ExchangeTrace -RowId $CurrentRowId -Message "Calculation succeeded. Session ID: $($Quote.SessionId). Proceeding under batch approval."

            Write-ExchangeTrace -RowId $CurrentRowId -Message "Submitting exchange. Session ID: $($Quote.SessionId)."
            if ($Mock) {
                Write-ExchangeTrace -RowId $CurrentRowId -Message 'Simulating Invoke-AzReservationExchange. No changes submitted to Azure.'
                $Result = [pscustomobject]@{
                    Status = 'Succeeded'
                    SessionId = $Quote.SessionId
                    Mock = $true
                }
            }
            else {
                $Result = Invoke-AzReservationExchange -SessionId $Quote.SessionId -Confirm:$false -ErrorAction Stop
            }
            $Result | Format-List * | Out-Host
            if ($Result.Status -ne 'Succeeded') {
                throw "Exchange returned status '$($Result.Status)'. Check Azure before retrying."
            }

            $Succeeded++
            Write-ExchangeTrace -RowId $CurrentRowId -Message "Reservation exchange completed successfully. Session ID: $($Quote.SessionId)."
        }
    }
    catch {
        $Failed = $true
        Write-ExchangeTrace -RowId $CurrentRowId -Message "ERROR: $($_.Exception.Message) Batch stopped. Check the log and Azure state before retrying; completed exchanges are not rolled back."
        throw
    }
    finally {
        if ($TranscriptStarted) {
            Write-ExchangeTrace -Message "Batch ended. Attempted=$Attempted; Succeeded=$Succeeded; Skipped=$Skipped; Failed=$Failed."
            Stop-Transcript | Out-Null
        }
    }
}
#endregion Main Execution