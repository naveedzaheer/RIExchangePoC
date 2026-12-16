---
title: Azure Reservation Exchange PoC
description: Exchange Azure reservations from a CSV with batch approval and transcript logging.
---

## Overview

This proof of concept exchanges Azure reservations listed in a CSV file.
[RIExcahnger.ps1](./RIExcahnger.ps1) retrieves each reservation's purchase
settings from Azure and appends `-MACC2027` to the replacement display name.
It preserves scope, billing, term, quantity, renewal, resource type, SKU,
region, and applicable resource-specific purchase settings.

> [!CAUTION]
> Live mode performs real reservation exchanges, not in-place renames.
> Azure determines eligibility, replacement pricing, and new term dates.
> Approval authorizes all selected exchanges before quotes are calculated.
> Quotes are displayed and submitted without further approval. Completed
> exchanges are not rolled back if a later record fails.

## Prerequisites

* PowerShell 7 or later (`pwsh`)
* An interactive terminal for batch approval
* For live mode, the `Az.Accounts` and `Az.Reservations` PowerShell modules
* For live mode, an Azure account with permission to exchange the source
  reservations and purchase replacements

Install the modules in PowerShell 7 before using live mode:

```powershell
Install-Module -Name Az.Accounts, Az.Reservations -Scope CurrentUser
```

The script calls `Connect-AzAccount -Scope Process` in live mode.
Mock mode requires neither Azure modules nor an Azure connection.

## Try mock mode first

From the repository directory in PowerShell 7, run:

```powershell
.\RIExcahnger.ps1 -FileName .\RIExchange.sample.csv -Mock $true -NumberOfRecords 2
```

Mock mode simulates Azure calls, displays synthetic settings and results,
and still prompts for approval and writes a transcript. Enter exactly
`EXCHANGE` (case-sensitive) once to simulate the entire selected batch.
Any other response cancels the batch without processing any records.

> [!IMPORTANT]
> [RIExchange.sample.csv](./RIExchange.sample.csv) contains 1,000 synthetic
> records, not real Azure reservation IDs. Mock results do not validate pricing,
> SKU availability, or exchange eligibility. Do not use the sample for live exchanges.

## Prepare your CSV

Create a CSV with these required columns:

```csv
ReservationOrderId,ReservationId
```

Add one reservation per data record using verified Azure IDs. Both values
must be non-empty GUIDs; the all-zero GUID is rejected. Other columns are ignored.
All selected records are validated before authentication or exchange submission.

Record numbers are assigned from CSV order, starting at `1` after the header.
A `RowId` column in the CSV is ignored.

## Run a live exchange

Start with one verified record:

```powershell
.\RIExcahnger.ps1 -FileName .\reservations.csv -NumberOfRecords 1 -LogFile .\exchange.log
```

After validating the selected CSV records, the script requests approval once
for the entire batch. Enter exactly `EXCHANGE` to proceed. Any other response
cancels the batch before authentication or Azure calls.

For each approved record, the script:

1. Retrieves the existing reservation and validates the required purchase settings.
2. Displays the replacement settings and calculates an exchange quote.
3. Displays the quote and validates its status and session ID.
4. Submits the exchange without another approval prompt.
5. Displays the result before continuing to the next record.

Omitting `-Mock` runs live Azure commands. There is no unattended approval option.

To select a later range of records:

```powershell
.\RIExcahnger.ps1 -FileName .\reservations.csv -StartFromRowId 101 -NumberOfRecords 10
```

This processes up to 10 records starting at data record 101, inclusively.
If the start exceeds the number of records, no Azure calls are made.

## Parameters

| Parameter          | Default                         | Description                                                     |
|--------------------|---------------------------------|-----------------------------------------------------------------|
| `-FileName`        | Required                        | Input CSV path.                                                 |
| `-StartFromRowId`  | `1`                             | Inclusive starting data record number; must be positive.         |
| `-NumberOfRecords` | All remaining records           | Maximum number of selected records; must be positive.            |
| `-LogFile`         | Timestamped log beside script   | Transcript path; parent directory must already exist.            |
| `-Mock`            | `$false`                        | Boolean parameter; pass `-Mock $true` to simulate Azure commands. |

For built-in script help:

```powershell
Get-Help .\RIExcahnger.ps1 -Full
```

## Logs and recovery

The transcript includes timestamped activity, record numbers, replacement
settings, quotes, results, errors, and a final batch summary. By default, its name
is `RIExchange-yyyyMMdd-HHmmss-fff.log` beside the script. Existing logs are
appended to. The log path must not be the input CSV path.

Declining approval skips the entire batch. An error stops the batch, and no
exchange is automatically retried.

> [!WARNING]
> Before restarting, review both the transcript and Azure reservation state,
> especially after submission errors. `-StartFromRowId` selects records; it is
> not a checkpoint and does not prevent duplicate submissions. Keep CSV record
> order unchanged when using record numbers to select remaining work.

Transcripts can contain reservation IDs, billing and scope identifiers, and
financial details. Store them securely and review them before sharing.
