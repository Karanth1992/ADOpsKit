# AGENTS.md — ADOpsKit

Guidance for AI coding agents and contributors building or modifying PowerShell functions in **ADOpsKit** (`v1.7.0`).

> **Scope & source of truth:** Everything below reflects the current repository state at `v1.7.0`, harmonized with Windows/AD security hardening and PowerShell 5.1 engineering best practices. Follow this file and [Private/Helpers.ps1](Private/Helpers.ps1) when resolving ambiguities with generic PS 5.1 snippets.

## 1. Repository Architecture

| Path | Role | Exported / Packaged? |
| --- | --- | --- |
| [ADOpsKit.psd1](ADOpsKit.psd1) | Module manifest (`ModuleVersion`, `CompatiblePSEditions = @('Desktop','Core')`, explicit `FunctionsToExport`) | Yes |
| [ADOpsKit.psm1](ADOpsKit.psm1) | Loader that dot-sources all `Private/*.ps1` first, then all `Public/*.ps1` | Yes |
| [Private/Helpers.ps1](Private/Helpers.ps1) | Shared internal helpers prefixed `*-ADOK*` (never exported) | Yes |
| `Public/<Verb-Noun>.ps1` | One file per exported public function (17 functions currently) | Yes |
| [en-US/about_ADOpsKit.help.txt](en-US/about_ADOpsKit.help.txt) | Module-level `Get-Help about_ADOpsKit` topic | Yes |
| `Tests/*.Tests.ps1` | Pester v5 tests: [ADOpsKit.Module.Tests.ps1](Tests/ADOpsKit.Module.Tests.ps1) + one file per public function | No (CI only) |
| [.pssa.psd1](.pssa.psd1) | PSScriptAnalyzer settings + PS 5.1 & 7.0 compatibility profiles | No (CI only) |
| [.github/workflows/pssa.yml](.github/workflows/pssa.yml) | Push/PR CI: PSScriptAnalyzer + Pester (excludes `Integration` tag) | No |
| [.github/workflows/publish.yml](.github/workflows/publish.yml) | Tag-triggered (`v*.*.*`) PSGallery publish from a clean staged folder | No |

### Module Loading Rule

`ADOpsKit.psm1` dot-sources every file in `Public/` unconditionally at `Import-Module` time.

- **Never** put `#Requires -Modules ActiveDirectory` (or `GroupPolicy`, `ADSync`, etc.) or top-level `Import-Module` for optional RSAT/server modules at the top of a file in `Public/`. It breaks `Import-Module ADOpsKit` on machines without RSAT (including CI). Load modules at runtime inside the function body with `Import-Module <Name> -ErrorAction Stop`.
- Keep one `function <Verb-Noun> { ... }` per file in `Public/`, named `<Verb-Noun>.ps1`, using an approved verb (`Get-Verb`), and add its exact name to `FunctionsToExport` in [ADOpsKit.psd1](ADOpsKit.psd1). No wildcards.

## 2. Hard Engineering Constraints

1. **No WinRM / PSRemoting.** Remote collection uses LDAP (`System.DirectoryServices`), SMB (`\\DC\C$`, `SYSVOL`, `NETLOGON`), RPC/TCP, CLI tools (`dcdiag.exe /s:`, `repadmin.exe`), or CIM **over an explicit DCOM session**. Never use `Invoke-Command -ComputerName`, bare `Get-CimInstance -ComputerName` (defaults to WSMan), or `Get-SmbShare -CimSession`.
2. **Windows PowerShell 5.1 + PowerShell 7.x dual compatibility.** The manifest declares `CompatiblePSEditions = @('Desktop', 'Core')` and `PowerShellVersion = '5.1'`. CI enforces `PSUseCompatibleCommands` and `PSUseCompatibleSyntax` against both 5.1 and 7.0 via [.pssa.psd1](.pssa.psd1).
   - Never use `Get-WmiObject`, `[WMIClass]`, or `Get-Service -ComputerName` (absent in PowerShell 7). Use `New-ADOKDcomCimSession` / `Get-ADOKCimInstance` instead.
   - Never use PS 7-only syntax: no ternary (`?:`), no null-coalescing (`??` / `??=`), and no `ForEach-Object -Parallel`. Use `if/else` and runspaces (`Invoke-ADOKWithTimeout`) when concurrency or timeouts are needed.
   - CIM returns real CLR types (e.g., `LastBootUpTime` and `TimeGenerated` are `[datetime]`). Never call WMI-only methods like `.ConvertToDateTime()`.
   - Windows PowerShell-only modules (`GroupPolicy`, `ADSync`) must run through `Invoke-ADOKWindowsPowerShell` on PowerShell 7 so nested properties are read from real objects inside `WinPSCompatSession` (a local child process pipe, not WinRM), returning only flat values.
   - Pass `-NoTypeInformation` to `Export-Csv` only when `$PSVersionTable.PSVersion.Major -lt 6` (PS 7 never writes type info and 7.7+ warns the flag is obsolete).
3. **`Set-StrictMode -Version Latest` everywhere.** Guard filtered pipeline results and collection returns with `@(...)` before reading `.Count`, because zero results collapse to `$null` and a single result collapses to a bare scalar across call boundaries.
4. **No aliases.** Always write full cmdlet names (`Where-Object`, `ForEach-Object`, `Select-Object`, `Sort-Object`).
5. **Path parameter correctness.**
   - Use `-LiteralPath` for `Test-Path`, `Out-File`, `Export-Csv`, `Import-Csv`, `Set-Content`, `Get-Content`, `Split-Path`, `Move-Item`, `Remove-Item`.
   - **Use `-Path` (NOT `-LiteralPath`) for `New-Item`.** `New-Item` has no `-LiteralPath` parameter on any PowerShell version (and does not expand wildcards). That mismatch broke 13 of 14 functions in v1.5.1/1.5.2.
6. **Input & output escaping.**
   - Escape every AD-sourced or external value interpolated into HTML/SVG/XML reports with `ConvertTo-ADOKXmlEscaped`.
   - Build XPath 1.0 event-log filter string literals with `ConvertTo-ADOKXPathStringLiteral` (handles `'`, `"`, and `concat()`).
   - Escape untrusted values inserted into LDAP/ADSI filters (RFC 4515: `\`, `*`, `(`, `)`, NUL) — never interpolate raw user input directly into `DirectorySearcher.Filter`.
7. **Secrets & least surprise.**
   - Never write plaintext passwords to disk, config JSON, repo history, or generated task scripts. Prefer **gMSA** (`DOMAIN\svc-name$`) for service accounts and scheduled tasks; use `Protect-ADOKMachineSecret` (DPAPI `LocalMachine`) with locked-down folder ACLs only when a secret (e.g., SMTP password) must rest locally, and treat ACL failure as fatal when a secret was written.
   - Free any decrypted BSTR handles in a `finally` block.
   - Under `-WhatIf`, perform **no** live AD authentication, remote changes, or misleading "completed/created" messages.
8. **Fail honestly.** Never report "All OK", "Passed", or "All ports open" when a discovery call returned empty, a check failed to run, or an export threw. Emit `UNKNOWN`, `Failed`, a structured error record, or `Write-Error` and return.
9. **Atomic state files.** For recurring monitors/heartbeats that persist JSON state, write to a temp file and swap into place with `Move-Item -LiteralPath $tmp -Destination $dest -Force`, and self-heal on a corrupted JSON file.
10. **Idempotent, safe-to-rerun, readable at 3am.** Re-running a script should never corrupt state or produce duplicate/ambiguous output. Default report paths live under `C:\ADOpsKit\Reports\<FunctionName>\` and accept an override parameter (`-OutputFolder`, `-OutputPath`, or `-ExportPath`).

## 3. Security & AD Hardening Standards

Apply these controls whenever writing, reviewing, or documenting AD automation, scheduled tasks, delegation designs, or hardening scripts.

### Tiered Administration Model

State the operating **Tier** in `.NOTES` for every privileged script, scheduled task, or delegation design:

| Tier | Assets & Accounts | Hard Rule |
| --- | --- | --- |
| **Tier 0** | Domain Controllers, AD FS, PKI, Entra Connect servers, and their admins (most ADOpsKit functions) | Never log on interactively to Tier 1 or Tier 2 assets |
| **Tier 1** | Member servers, application/database servers, and their admins | Never log on interactively to Tier 2 assets |
| **Tier 2** | Workstations and helpdesk/end-user support accounts | Scoped strictly to workstation/support tasks |

### Credential, Delegation, and Execution Controls

| Security Need | Required Control | Notes |
| --- | --- | --- |
| Scheduled task / service account | **gMSA** (`DOMAIN\svc-name$`, no static password) | Use `New-ADServiceAccount` + `PrincipalsAllowedToRetrieveManagedPassword` scoped to automation hosts. Avoid static passwords. |
| Local admin password reuse | **Windows LAPS** (preferred over legacy LAPS) | Delegate read access to the right Tier group (`Set-LapsADReadPasswordPermission`), not Domain Admins by default. |
| Privileged Tier 0 accounts | **Protected Users** group (test compatibility first) | Disables NTLM, DES, and CredSSP for members — verify before rolling out to service/legacy accounts. |
| Narrow delegated AD/server tasks | **JEA** (`.psrc` + `.pssc`, `-RunAsVirtualAccount`) | Map every JEA endpoint to a Tier and restrict to exact cmdlets/parameters. **Note:** JEA endpoints require PSRemoting/WinRM, so use JEA only as a separate delegation design where WinRM is permitted — never introduce it as a dependency inside ADOpsKit functions. |
| Script execution restriction | **AppLocker / WDAC** (+ **Constrained Language Mode**) | **Execution Policy is a safety rail, not a security boundary** (trivially bypassed via `-ExecutionPolicy Bypass`). Always state this plainly in security guidance. |

### Logging, CLM, and Code Safety

- **Auditing & detection:** Recommend GPO-delivered **Script Block Logging** (Event ID 4104), **Module Logging** (`*`), and **Transcription** on Tier 0/1 assets at minimum (ideally fleet-wide), shipped to a SIEM with alert rules for obfuscated `-EncodedCommand`, `DownloadString`, and `IEX`. Logging that is not reviewed is a checkbox, not a control.
- **AMSI:** Keep AMSI enabled; never propose blanket disables.
- **Constrained Language Mode (CLM) awareness:** Policy-driven via WDAC/AppLocker (not toggled per session). Note explicitly when a script uses features blocked under CLM — arbitrary `New-Object` .NET types, `Add-Type` (e.g., `Protect-ADOKMachineSecret` / `System.Security`), COM objects, or unapproved .NET methods — so operators running CLM-enforced hosts know they must sign/allow-list the script under WDAC/AppLocker.
- **No secret leakage:** Never embed credentials in scripts, hardcode internal hostnames/domains/shares, or rely on `.pssa.psd1` rule exclusions (`PSAvoidUsingPlainTextForPassword` is excluded for legacy reasons in `.pssa.psd1` — do not treat that as permission to handle plaintext passwords).

### Security Anti-Patterns

| Anti-Pattern | Risk | Required Approach |
| --- | --- | --- |
| Static-password service accounts | Never rotates; frequent breach pivot | gMSA (or DPAPI + strict ACLs only where gMSA cannot apply, e.g., SMTP secret) |
| Shared local admin passwords | Pass-the-hash fleet compromise | Windows LAPS |
| Domain Admins for routine delegation | Excessive blast radius | Least-privilege AD ACLs or Tier-mapped JEA endpoint (where WinRM is allowed) |
| Treating Execution Policy as security | Trivially bypassed | AppLocker / WDAC + CLM |
| Local logging with no SIEM alerts | No detection | Ship Event ID 4104 + transcripts to SIEM with alerts |
| Flat admin model (no tiers) | Workstation phish → domain takeover | Enforce Tier 0/1/2 logon restrictions |

## 4. PowerShell 5.1 & 7.x Patterns and Gotchas

### Reconciling Legacy PS 5.1 Guidance with ADOpsKit v1.6.0

| Topic | Generic PS 5.1 Guidance | ADOpsKit v1.6.0 Rule (Takes Precedence Here) |
| --- | --- | --- |
| Remote WMI (WinRM blocked) | `Get-WmiObject` / `[WMI]` / `[WMISearcher]` | Use CIM **over an explicit DCOM session** (`New-ADOKDcomCimSession` / `Get-ADOKCimInstance`). `Get-WmiObject` is absent on PS 7. Use `Get-WmiObject` only in strictly PS 5.1-only standalone legacy scripts. |
| Remote WMI (WinRM allowed) | `Get-CimInstance -ComputerName` | **Never** use bare `-ComputerName` inside ADOpsKit (assumes WinRM). |
| Top-level `Import-Module` / `#Requires` | Put at top of script | Never put `#Requires -Modules` or RSAT `Import-Module` at top of `Public/*.ps1`; load at runtime inside the function body. |
| `.pssa.psd1` target profiles | Target `5.1` only | Must pass BOTH `5.1` and `7.0` (`PSUseCompatibleCommands` + `PSUseCompatibleSyntax`). |
| `Write-Host` | Avoid for data output | Use `Write-Output`/`return` for data and structured failure objects; reserve `Write-Host` (or `Write-ADOK*`) strictly for human-facing progress/status. |

### ADSI & COM Patterns

- **ADSI (`System.DirectoryServices`):**
  - Always reuse `New-ADOKLdapSearcher` / `Get-ADOKLdapAttr` when querying without ADWS.
  - Always call `$searcher.Dispose()` (and `$entry.Dispose()` if created directly) in a `finally` block.
  - Check `$result.Properties[$attr].Count -gt 0` before indexing `[0]` under `Set-StrictMode -Version Latest`.
  - Escape untrusted filter values (RFC 4515) before building `DirectorySearcher.Filter`.
- **COM automation:** Always release every COM object explicitly in `finally` to prevent handle/memory leaks (`[void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($obj)`), followed by `[System.GC]::Collect()` and `[System.GC]::WaitForPendingFinalizers()` for out-of-process COM servers like Office.
- **PowerShell classes:** Test carefully on PS 5.1 before relying on inheritance/interface patterns; prefer `[pscustomobject]` or `[ordered]@{}` for data records.
- **Module auto-loading:** Behaves inconsistently across Server 2012 R2–2022 PS 5.1 builds; always import required modules explicitly inside the function body (or at top of standalone scripts).

### Output & Error Handling

- Wrap every remote/external operation in `try/catch/finally` with targeted cleanup in `finally`.
- Prefer emitting **structured result/failure objects** (or explicit `Status = 'UNKNOWN' | 'Failed'` plus `Error` message) so callers can distinguish "0 results found" from "query failed".
- Isolate per-DC / per-domain errors so one unreachable host never aborts the rest of the run.
- State WMI-over-DCOM vs CIM-over-WSMan choices explicitly in a comment so future readers know they are deliberate.

## 5. Reusable Private Helpers (`Private/Helpers.ps1`)

Always check and reuse these before writing new boilerplate:

| Helper | Purpose |
| --- | --- |
| `Start-ADOKLog` / `Write-ADOKLog` / `Write-ADOKWarning` / `Stop-ADOKLog` | Operational log. Each public function calls `Start-ADOKLog` and wraps its body in `try/catch/finally` ending in `Stop-ADOKLog`; use `Write-ADOKWarning` instead of `Write-Warning`, and log beside `Write-Error`. Not inside runspaces or generated scripts |
| `Get-ADOKLdapDiagnosticLevel` | Reads a DC's LDAP Interface Events diagnostic level over DCOM |
| `Test-ADOKTcpPort` | Async TCP port probe with timeout returning `[bool]` |
| `Test-ADOKTcpPortDetail` | Async TCP port probe returning `PSCustomObject` (`Open`, `Status`, `ResponseMs`, `Error`) |
| `ConvertTo-ADOKXmlEscaped` | Escapes `& < > "` for safe HTML/XML/SVG embedding |
| `ConvertTo-ADOKXPathStringLiteral` | Builds safe XPath 1.0 string literals (`concat()` fallback) |
| `Write-ADOKStep` / `Write-ADOKOk` / `Write-ADOKWarn` | Consistent `[*]`, `[+]`, `[!]` console status output |
| `New-ADOKLdapSearcher` | Creates paged `System.DirectoryServices.DirectorySearcher` (no ADWS) |
| `Get-ADOKLdapAttr` | Reads a single attribute from an LDAP DN |
| `ConvertFrom-ADOKDistinguishedName` | Converts `DC=corp,DC=example,DC=com` to `corp.example.com` |
| `Get-ADOKDcNameFromNtdsDN` | Extracts DC short name from an `NTDS Settings` DN |
| `Protect-ADOKMachineSecret` | Machine-scoped DPAPI encryption returning a Base64 string |
| `Invoke-ADOKWithTimeout` | Runs a scriptblock in a separate runspace with wall-clock timeout |
| `New-ADOKDcomCimSession` | Opens a CIM session explicitly over DCOM (caller closes in `finally`) |
| `Get-ADOKCimInstance` | One-off DCOM CIM class/WQL query that auto-closes its session |
| `Invoke-ADOKWindowsPowerShell` | Executes `GroupPolicy` / `ADSync` blocks inside `WinPSCompatSession` on PS 7, in-process on PS 5.1 |
| `Get-ADOKSccmEvalStateName` | Maps SCCM `CCM_SoftwareUpdate.EvaluationState` integers to readable labels |
| `Test-ADOKPendingReboot` | Checks CBS, Windows Update, and `PendingFileRenameOperations` over DCOM CIM (`StdRegProv`) |

If a new helper is shared by 2+ functions, add it to [Private/Helpers.ps1](Private/Helpers.ps1) using the `Verb-ADOKNoun` naming convention and include `.SYNOPSIS` and `.NOTES` (`Internal ADOpsKit helper. Not exported.`).

## 6. Function Blueprint

Use [Public/Get-ADForestHealth.ps1](Public/Get-ADForestHealth.ps1) (HTML report), [Public/Test-DCPortHealth.ps1](Public/Test-DCPortHealth.ps1) (compact CSV check), [Public/Get-EntraConnectSyncStatus.ps1](Public/Get-EntraConnectSyncStatus.ps1) (`WinPSCompatSession` pattern), and [Public/Enable-DCPerformanceBaseline.ps1](Public/Enable-DCPerformanceBaseline.ps1) (`SupportsShouldProcess` + DCOM `Win32_Process.Create`) as canonical references.

Every public function should follow this shape:

1. **Function wrapper & comment-based help:**
   - `.SYNOPSIS`, `.DESCRIPTION` (explicitly state whether WinRM is not used / how remote collection works).
   - One `.PARAMETER` block per parameter.
   - At least one `.EXAMPLE` using sanitized placeholders (`contoso.com`, `DC01`, `example.com` — never real/internal names).
   - `.OUTPUTS` describing returned `[PSCustomObject]` properties or emitted files.
   - `.NOTES` containing `Author`, `Website`, `Version`, **read-only vs mutating**, **AD Tier (Tier 0/1/2)**, required modules/permissions, **CLM compatibility note** (if using `Add-Type`/COM/direct .NET), and `Runs on Windows PowerShell 5.1 and PowerShell 7.x (Windows).`
2. **Attributes & `param()` block:**
   - `[CmdletBinding()]` — add `(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')` (or `'High'`) for any function that modifies files on remote hosts, services, tasks, or AD.
   - Typed parameters with validation attributes (`[ValidateRange()]`, `[ValidateSet()]`, `[ValidateNotNullOrEmpty()]`).
3. **Body:**
   - `Set-StrictMode -Version Latest` immediately after `param()`.
   - Clearly separated section banners (`# ============ CONFIGURATION ============`, `# ============ MAIN ============`, `# ============ OUTPUT ============`, `# ============ EXPORT ============`).
   - Isolate per-DC / per-domain remote calls in `try/catch` so one unreachable target never aborts the rest of the run.
   - Before writing output files, create missing folders with:

     ```powershell
     if (-not (Test-Path -LiteralPath $OutputFolder)) {
         New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
     }
     ```

   - For CSV exports, use the PS 5.1/7-safe pattern:

     ```powershell
     $csvTypeInfo = if ($PSVersionTable.PSVersion.Major -lt 6) { @{ NoTypeInformation = $true } } else { @{} }
     $results | Export-Csv -LiteralPath $ExportPath @csvTypeInfo -ErrorAction Stop
     ```

   - Close every `New-ADOKDcomCimSession` (and dispose any `DirectorySearcher` / COM object) in a `finally` block.
   - Write human-facing `Host` status lines cleanly (`PSAvoidUsingWriteHost` is excluded in [.pssa.psd1](.pssa.psd1)), never mixing them into structured output.

## 7. Testing Conventions (`Tests/`)

Every public function needs a matching `Tests/<FunctionName>.Tests.ps1` using Pester v5:

- Always import the manifest at the top: `Import-Module "$PSScriptRoot\..\ADOpsKit.psd1" -Force -ErrorAction Stop`.
- **Module-level checks** ([Tests/ADOpsKit.Module.Tests.ps1](Tests/ADOpsKit.Module.Tests.ps1)): automatically verify every function in `FunctionsToExport` is exported and has both `.SYNOPSIS` and `.DESCRIPTION`.
- **Safe CI unit tests (no `-Tag`):**
  - Parameter defaults and validation attributes inspected via `(Get-Command <Name>).ScriptBlock.Ast.Body.ParamBlock.Parameters` and `Parameters.ContainsKey('WhatIf')`.
  - Mocked execution tests (preferred for new/changed functions — see [Tests/Test-DCPortHealth.Tests.ps1](Tests/Test-DCPortHealth.Tests.ps1) and [Tests/Get-InsecureLDAPBinds.Tests.ps1](Tests/Get-InsecureLDAPBinds.Tests.ps1)): stub missing RSAT cmdlets in `BeforeAll` (`if (-not (Get-Command Get-ADDomainController -ErrorAction SilentlyContinue)) { function global:Get-ADDomainController { param([string]$Filter) } }`), use `Mock -ModuleName ADOpsKit ...`, write to `$TestDrive`, and exercise real folder creation, parsing, empty-result handling, and CSV/HTML output.
- **Environment-dependent tests:** Put inside `Context "..." -Tag 'Integration'`. CI excludes `Integration`. Never write live-invocation tests for interactive, elevated, or broad-mutation functions.

## 8. Local Verification Commands

Run both checks before finishing any change (must produce zero warnings/errors and zero failures):

```powershell
# 1. Lint + PS 5.1/7 compatibility check (same as CI)
$results = @('./Public', './Private') | ForEach-Object {
    Invoke-ScriptAnalyzer -Path $_ -Recurse -Severity Warning,Error -Settings .pssa.psd1
}
if ($results) { $results | Format-Table -AutoSize; throw 'PSScriptAnalyzer failed.' }

# 2. Pester v5 unit tests (excludes Integration tag, same as CI)
Import-Module Pester -MinimumVersion 5.0
$config = New-PesterConfiguration
$config.Run.Path          = './Tests'
$config.Filter.ExcludeTag = 'Integration'
$config.Output.Verbosity  = 'Detailed'
$result = Invoke-Pester -Configuration $config
if ($result.FailedCount -gt 0) { throw "$($result.FailedCount) test(s) failed." }
```

Also verify the module imports cleanly on Windows PowerShell 5.1 (`powershell.exe`) and PowerShell 7 (`pwsh`) when available.

## 9. Checklist for Adding a New Function

1. Create `Public/<Verb-Noun>.ps1` using an approved verb, following Section 6, hardening rules in Section 3, and reusing [Private/Helpers.ps1](Private/Helpers.ps1).
2. Add `'<Verb-Noun>'` to `FunctionsToExport` in [ADOpsKit.psd1](ADOpsKit.psd1).
3. Add a matching `Tests/<Verb-Noun>.Tests.ps1` covering parameter defaults/validation, mocked CI execution (folder creation, parsing, empty/error path), and optional `-Tag 'Integration'` tests.
4. Update [en-US/about_ADOpsKit.help.txt](en-US/about_ADOpsKit.help.txt) and [README.md](README.md) function table; add a note under `CHANGELOG.md` if user-visible.
5. Do **not** bump `ModuleVersion` inside a feature PR (release tags `v<ModuleVersion>` trigger [publish.yml](.github/workflows/publish.yml), which checks tag == manifest version and matching `CHANGELOG.md` entry).
6. Run both verification commands in Section 8 and confirm clean output.
7. Double-check for leaked internal server names, domains, shares, credentials, or usernames in examples and comments.

## 10. Standalone PowerShell Scripts

When building standalone `.ps1` scripts *outside* this module in the same style:

- Keep the exact same baseline (`Set-StrictMode -Version Latest`, `[CmdletBinding()]`, typed validated `param()`, full comment-based help including `.OUTPUTS` and Tier label, `SupportsShouldProcess` when mutating, no WinRM, no aliases, `New-Item -Path`, `-LiteralPath` on other file cmdlets, PS 5.1 + 7 compatibility, XML/XPath/LDAP escaping, COM/ADSI disposal in `finally`, atomic state writes, gMSA over static passwords).
- Include `#Requires -Version 5.1` (and explicit `Import-Module` if needed) at the top of standalone scripts — this rule differs from module `Public/*.ps1` files, which must never have `#Requires -Modules`.
- If a standalone script is explicitly **PS 5.1-only** (e.g., targeting Server 2012 R2 without PS 7), note that in `.NOTES` and `#Requires -Version 5.1`; only then is `Get-WmiObject` acceptable as a DCOM fallback.
- Inline only the minimal helpers needed from [Private/Helpers.ps1](Private/Helpers.ps1) (since there is no `.psm1` dot-source loader), keeping their exact semantics (especially DCOM CIM sessions and `WinPSCompatSession` handling).
- Run `Invoke-ScriptAnalyzer -Path <script.ps1> -Severity Warning,Error -Settings .pssa.psd1` against the same ruleset.
