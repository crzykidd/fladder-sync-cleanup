<#
.SYNOPSIS
    Cleans up watched episodes from Fladder sync folders across one or more
    Jellyfin servers.

.DESCRIPTION
    For each (server, user) pair in the config, queries Jellyfin for played
    episodes and removes the corresponding video content from the local
    Fladder sync directory. Folder shells and metadata (data.json,
    overlay.json, images) are preserved so Fladder's UI doesn't glitch.

    Per-user Jellyfin access tokens are stored in Windows Credential Manager
    under the target name format FladderCleanup:<user>@<server>. Tokens are
    obtained once interactively via -SetupCredential; passwords are never
    written to disk and admin/server-wide API keys are not used.

.PARAMETER ConfigPath
    Path to the config file. Defaults to fladder-cleanup.config.json next to
    the script.

.PARAMETER UserName
    Optional. Limit operation to a specific user. When combined with
    -ServerName, targets exactly that one user@server pair.

.PARAMETER ServerName
    Optional. Limit operation to a specific server. Without -UserName, targets
    every user on that server.

.PARAMETER SetupCredential
    Interactive: prompts for Jellyfin username/password per targeted user,
    authenticates against the user's server, stores the resulting access
    token. Retained for legacy/scripted use. For new entries prefer
    -AddUser; for refreshing a single existing entry's token prefer
    -RefreshToken.

.PARAMETER AddUser
    Interactive flow to add a Jellyfin user (and optionally a new server)
    to the config. Prompts for server selection, friendly user name, and
    Jellyfin credentials; saves the access token to Credential Manager and
    writes the new entry to the config (with a .bak backup).

.PARAMETER RefreshToken
    Re-authenticate an existing config entry and overwrite its stored
    access token. Pass -UserName and -ServerName together to target a
    specific entry, or pass neither for an interactive picker. Does not
    modify the config file.

.PARAMETER DryRun
    Show what would be deleted without actually deleting anything.

.PARAMETER VerboseLog
    Print extra detail to the console (always written to log file regardless).

.PARAMETER Help
    Display detailed help and exit. Equivalent to:
    Get-Help .\Invoke-FladderCleanup.ps1 -Detailed

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -Help
    Print detailed help and exit.

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -SetupCredential
    Walk every (server, user) pair and prompt for each user's Jellyfin
    password, then store access tokens.

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -SetupCredential -ServerName home -UserName matt
    Set up the credential for one specific user on one specific server.

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -AddUser
    Interactively add a user (or new server) to the config and save its token.

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -RefreshToken
    Pick a configured user@server interactively and refresh its token.

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -RefreshToken -ServerName home -UserName matt
    Refresh the token for matt@home directly, no picker.

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -DryRun
    Show what cleanup would do for every (server, user) pair.

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -ServerName home
    Run cleanup for every user on the 'home' server.

.EXAMPLE
    .\Invoke-FladderCleanup.ps1 -UserName matt
    Run cleanup for every entry named 'matt' across all servers.

.NOTES
    Requires PowerShell 5.1+ (default on Windows 10/11). Uses Windows Credential
    Manager via P/Invoke; no third-party modules required.

    Authentication model: each (server, user) pair authenticates with that
    Jellyfin user's username/password once. The resulting access token is
    saved under FladderCleanup:<user>@<server>. No passwords are stored.
    No admin/server-wide API keys are used.
#>

[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'fladder-cleanup.config.json'),
    [string]$UserName,
    [string]$ServerName,
    [switch]$SetupCredential,
    [switch]$AddUser,
    [switch]$RefreshToken,
    [switch]$DryRun,
    [switch]$VerboseLog,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Get-Help -Name $PSCommandPath -Detailed | Out-String | Write-Host
    exit 0
}

#region Logging --------------------------------------------------------------

function Write-Log {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')][string]$Level = 'INFO',
        [string]$User
    )

    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $userPrefix = if ($User) { "[$User] " } else { '' }
    $line = "[$timestamp] [$Level] $userPrefix$Message"

    if ($script:LogPath) {
        try {
            Add-Content -Path $script:LogPath -Value $line -ErrorAction Stop
        } catch {
            Write-Warning "Failed to write to log file '$script:LogPath': $_"
        }
    }

    switch ($Level) {
        'INFO'  { Write-Host $line }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'DEBUG' { if ($VerboseLog) { Write-Host $line -ForegroundColor DarkGray } }
    }
}

#endregion

#region Config ---------------------------------------------------------------

function Read-JsonConfig {
    <#
    Reads a JSON config file that may contain // line comments and /* */ block
    comments. Strips comments while ignoring anything inside double-quoted
    strings, then parses with ConvertFrom-Json.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Config file not found: $Path"
    }

    $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop

    $sb = New-Object System.Text.StringBuilder
    $inString = $false
    $escaped = $false
    $i = 0
    while ($i -lt $raw.Length) {
        $c = $raw[$i]
        $next = if ($i + 1 -lt $raw.Length) { $raw[$i + 1] } else { [char]0 }

        if ($inString) {
            [void]$sb.Append($c)
            if ($escaped) { $escaped = $false }
            elseif ($c -eq '\') { $escaped = $true }
            elseif ($c -eq '"') { $inString = $false }
            $i++
            continue
        }

        if ($c -eq '"') {
            $inString = $true
            [void]$sb.Append($c)
            $i++
            continue
        }

        if ($c -eq '/' -and $next -eq '/') {
            while ($i -lt $raw.Length -and $raw[$i] -ne "`n") { $i++ }
            continue
        }

        if ($c -eq '/' -and $next -eq '*') {
            $i += 2
            while ($i + 1 -lt $raw.Length -and -not ($raw[$i] -eq '*' -and $raw[$i + 1] -eq '/')) { $i++ }
            $i += 2
            continue
        }

        [void]$sb.Append($c)
        $i++
    }

    try {
        return $sb.ToString() | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "Failed to parse config JSON: $_"
    }
}

function Test-ConfigValid {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        # Tolerates a missing-or-empty 'servers' field (used by -AddUser
        # bootstrap, where validation runs before any servers exist).
        [switch]$AllowEmptyServers
    )

    if (-not ($Config.PSObject.Properties.Name -contains 'fladderSyncRoot')) {
        throw "Config missing required field: fladderSyncRoot"
    }
    if (-not $AllowEmptyServers -and
        -not ($Config.PSObject.Properties.Name -contains 'servers')) {
        throw "Config missing required field: servers"
    }

    if ($Config.PSObject.Properties.Name -contains 'jellyfinUrl') {
        throw "Config has both legacy top-level 'jellyfinUrl' and new 'servers' array. Remove 'jellyfinUrl' (and 'allowSelfSignedCert' if at top level) — those fields now live inside each server entry."
    }

    if (-not (Test-Path -LiteralPath $Config.fladderSyncRoot)) {
        throw "fladderSyncRoot path does not exist: $($Config.fladderSyncRoot)"
    }

    $hasServers   = $Config.PSObject.Properties.Name -contains 'servers'
    $serversCount = if ($hasServers -and $Config.servers) { @($Config.servers).Count } else { 0 }
    if ($serversCount -eq 0) {
        if (-not $AllowEmptyServers) {
            throw "Config field 'servers' must be a non-empty array."
        }
        return
    }

    $serverNames = New-Object System.Collections.Generic.HashSet[string] ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($s in $Config.servers) {
        foreach ($k in @('name', 'jellyfinUrl', 'users')) {
            if (-not ($s.PSObject.Properties.Name -contains $k)) {
                throw "Each server entry requires a '$k' field."
            }
        }
        if ([string]::IsNullOrWhiteSpace($s.name)) {
            throw "Server entry has empty 'name'."
        }
        if (-not $serverNames.Add($s.name)) {
            throw "Duplicate server name: '$($s.name)'."
        }
        if ([string]::IsNullOrWhiteSpace($s.jellyfinUrl)) {
            throw "Server '$($s.name)' has empty 'jellyfinUrl'."
        }
        if (-not $s.users -or $s.users.Count -eq 0) {
            throw "Server '$($s.name)' has no users."
        }

        $userNames = New-Object System.Collections.Generic.HashSet[string] ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($u in $s.users) {
            foreach ($k in @('name', 'userId')) {
                if (-not ($u.PSObject.Properties.Name -contains $k) -or [string]::IsNullOrWhiteSpace($u.$k)) {
                    throw "Server '$($s.name)' has a user missing or empty '$k'."
                }
            }
            if (-not $userNames.Add($u.name)) {
                throw "Server '$($s.name)' has duplicate user name: '$($u.name)'."
            }
        }
    }
}

function Test-NeedsMigration {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Config)
    return ($Config.PSObject.Properties.Name -contains 'jellyfinUrl' -and
            -not ($Config.PSObject.Properties.Name -contains 'servers'))
}

function Write-MigratedConfig {
    <#
    Builds a multi-server config from the legacy single-server shape and
    writes it next to the original as <config>.migrated.json. Does not modify
    the live config; the user reviews and renames manually so they can
    sanity-check server name and verify any lost top-level keys.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$OriginalPath
    )

    if (-not $Config.users -or $Config.users.Count -eq 0) {
        throw "Legacy config has no 'users' array; nothing to migrate."
    }

    $migrated = [ordered]@{ fladderSyncRoot = $Config.fladderSyncRoot }
    foreach ($k in @('logPath', 'connectionTimeoutSec', 'abortIfFladderRunning')) {
        if ($Config.PSObject.Properties.Name -contains $k) {
            $migrated[$k] = $Config.$k
        }
    }

    $defaultServer = [ordered]@{
        name                = 'default'
        jellyfinUrl         = $Config.jellyfinUrl
        allowSelfSignedCert = if ($Config.PSObject.Properties.Name -contains 'allowSelfSignedCert') {
            [bool]$Config.allowSelfSignedCert
        } else { $false }
        users               = $Config.users
    }
    $migrated['servers'] = @($defaultServer)

    $header = @'
// Fladder Cleanup Configuration — managed by Invoke-FladderCleanup.ps1
// See README.md or fladder-cleanup.config.sample.json for field documentation.
// This file may be modified by the script (e.g., -AddUser); a backup is written to .bak before any change.

'@
    $json    = $migrated | ConvertTo-Json -Depth 10
    $outPath = "$OriginalPath.migrated.json"
    Set-Content -LiteralPath $outPath -Value ($header + $json) -Encoding UTF8
    return $outPath
}

function Get-ConfigValue {
    <#
    Helper: returns config value if present, else default. Avoids verbose
    PSObject.Properties.Name -contains checks at every callsite.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Key,
        $Default
    )

    if ($Config.PSObject.Properties.Name -contains $Key) {
        $val = $Config.$Key
        if ($null -ne $val) { return $val }
    }
    return $Default
}

function Write-ConfigWithBackup {
    <#
    Backs up <Path> to <Path>.bak (overwriting any existing .bak) and writes
    the supplied config object as JSON, prepended with the standard managed-
    file header. Returns the backup path. Caller is responsible for re-reading
    and re-validating the result; on validation failure, restore from the
    returned .bak path.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Path
    )

    $backupPath = "$Path.bak"
    if (Test-Path -LiteralPath $Path) {
        Copy-Item -LiteralPath $Path -Destination $backupPath -Force
    }

    $header = @'
// Fladder Cleanup Configuration — managed by Invoke-FladderCleanup.ps1
// See README.md or fladder-cleanup.config.sample.json for field documentation.
// This file may be modified by the script (e.g., -AddUser); a backup is written to .bak before any change.

'@

    $json = $Config | ConvertTo-Json -Depth 10

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $header + $json, $utf8NoBom)

    return $backupPath
}

#endregion

#region UI helpers ----------------------------------------------------------

function Select-FromList {
    <#
    Renders $Items as a numbered list using $Display, appends "[C] Cancel",
    and prompts. Returns the chosen item, or $null on cancel / exhausted
    attempts. Re-prompts on invalid input until $MaxAttempts is reached.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Items,
        [Parameter(Mandatory)][scriptblock]$Display,
        [string]$Prompt = 'Select',
        [int]$MaxAttempts = 3
    )

    $arr = @($Items)
    if ($arr.Count -eq 0) { return $null }

    for ($i = 0; $i -lt $arr.Count; $i++) {
        $rendered = & $Display $arr[$i]
        Write-Host ("  [{0}] {1}" -f ($i + 1), $rendered)
    }
    Write-Host "  [C] Cancel"

    $left = $MaxAttempts
    while ($left -gt 0) {
        $resp = Read-Host $Prompt
        $t = if ($null -eq $resp) { '' } else { $resp.Trim() }
        if ($t -match '^(c|cancel)$') { return $null }
        $n = 0
        if ([int]::TryParse($t, [ref]$n) -and $n -ge 1 -and $n -le $arr.Count) {
            return $arr[$n - 1]
        }
        $left--
        if ($left -gt 0) {
            Write-Host ("  Invalid selection. {0} attempt(s) remaining." -f $left) -ForegroundColor Yellow
        }
    }
    Write-Host "  Too many invalid attempts; cancelling." -ForegroundColor Yellow
    return $null
}

#endregion

#region TLS / cert handling ---------------------------------------------------

function Set-CertValidationPolicy {
    <#
    Configures .NET ServicePointManager to skip cert validation for the
    duration of this script run. Used only when allowSelfSignedCert=true
    in config. This does NOT persist beyond the current PowerShell process.

    We also force TLS 1.2 since some older Windows defaults still negotiate
    1.0/1.1, which Jellyfin may reject.
    #>
    [CmdletBinding()]
    param([bool]$AllowSelfSigned)

    # Always ensure TLS 1.2 is enabled (additive — keeps existing protocols)
    try {
        $current = [System.Net.ServicePointManager]::SecurityProtocol
        [System.Net.ServicePointManager]::SecurityProtocol = $current -bor [System.Net.SecurityProtocolType]::Tls12
    } catch {
        Write-Log -Level WARN -Message "Could not adjust TLS protocols: $_"
    }

    if ($AllowSelfSigned) {
        Write-Log -Level WARN -Message "allowSelfSignedCert=true: TLS certificate validation is DISABLED for this run."
        # Use a callback that always returns $true — accepts any cert.
        # Scope is process-wide for the duration of this script.
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    }
}

#endregion

#region Windows Credential Manager (P/Invoke) -------------------------------

if (-not ('FladderSync.CredMan' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace FladderSync {
    public class CredMan {

        public enum CRED_TYPE : uint {
            GENERIC = 1
        }

        public enum CRED_PERSIST : uint {
            SESSION = 1,
            LOCAL_MACHINE = 2,
            ENTERPRISE = 3
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct CREDENTIAL {
            public uint Flags;
            public uint Type;
            public IntPtr TargetName;
            public IntPtr Comment;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
            public uint CredentialBlobSize;
            public IntPtr CredentialBlob;
            public uint Persist;
            public uint AttributeCount;
            public IntPtr Attributes;
            public IntPtr TargetAlias;
            public IntPtr UserName;
        }

        [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern bool CredRead(string target, uint type, uint reservedFlag, out IntPtr credentialPtr);

        [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern bool CredWrite([In] ref CREDENTIAL userCredential, [In] uint flags);

        [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern bool CredDelete(string target, uint type, uint flags);

        [DllImport("advapi32.dll", SetLastError = true)]
        public static extern void CredFree([In] IntPtr credentialPtr);
    }
}
"@
}

function Save-CredentialEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TargetName,
        [Parameter(Mandatory)][string]$UserField,
        [Parameter(Mandatory)][string]$Secret
    )

    $blobBytes = [System.Text.Encoding]::Unicode.GetBytes($Secret)
    $blobPtr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($blobBytes.Length)
    try {
        [System.Runtime.InteropServices.Marshal]::Copy($blobBytes, 0, $blobPtr, $blobBytes.Length)

        $cred = New-Object FladderSync.CredMan+CREDENTIAL
        $cred.Flags = 0
        $cred.Type = [uint32][FladderSync.CredMan+CRED_TYPE]::GENERIC
        $cred.TargetName = [System.Runtime.InteropServices.Marshal]::StringToHGlobalUni($TargetName)
        $cred.CredentialBlobSize = [uint32]$blobBytes.Length
        $cred.CredentialBlob = $blobPtr
        $cred.Persist = [uint32][FladderSync.CredMan+CRED_PERSIST]::LOCAL_MACHINE
        $cred.UserName = [System.Runtime.InteropServices.Marshal]::StringToHGlobalUni($UserField)

        $ok = [FladderSync.CredMan]::CredWrite([ref]$cred, 0)
        if (-not $ok) {
            $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            throw "CredWrite failed (Win32 error $err) for target '$TargetName'."
        }

        if ($cred.TargetName -ne [IntPtr]::Zero) { [System.Runtime.InteropServices.Marshal]::FreeHGlobal($cred.TargetName) }
        if ($cred.UserName -ne [IntPtr]::Zero) { [System.Runtime.InteropServices.Marshal]::FreeHGlobal($cred.UserName) }
    } finally {
        if ($blobPtr -ne [IntPtr]::Zero) { [System.Runtime.InteropServices.Marshal]::FreeHGlobal($blobPtr) }
    }
}

function Get-CredentialEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$TargetName)

    $credPtr = [IntPtr]::Zero
    $ok = [FladderSync.CredMan]::CredRead($TargetName, [uint32][FladderSync.CredMan+CRED_TYPE]::GENERIC, 0, [ref]$credPtr)
    if (-not $ok) {
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        if ($err -eq 1168) { return $null }
        throw "CredRead failed (Win32 error $err) for target '$TargetName'."
    }

    try {
        $cred = [System.Runtime.InteropServices.Marshal]::PtrToStructure($credPtr, [type]'FladderSync.CredMan+CREDENTIAL')
        $user = if ($cred.UserName -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::PtrToStringUni($cred.UserName)
        } else { '' }

        $secret = ''
        if ($cred.CredentialBlob -ne [IntPtr]::Zero -and $cred.CredentialBlobSize -gt 0) {
            $bytes = New-Object byte[] $cred.CredentialBlobSize
            [System.Runtime.InteropServices.Marshal]::Copy($cred.CredentialBlob, $bytes, 0, $cred.CredentialBlobSize)
            $secret = [System.Text.Encoding]::Unicode.GetString($bytes)
        }

        return @{ UserField = $user; Secret = $secret }
    } finally {
        [FladderSync.CredMan]::CredFree($credPtr)
    }
}

function Remove-CredentialEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$TargetName)

    $ok = [FladderSync.CredMan]::CredDelete($TargetName, [uint32][FladderSync.CredMan+CRED_TYPE]::GENERIC, 0)
    if (-not $ok) {
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        if ($err -eq 1168) { return $false }
        throw "CredDelete failed (Win32 error $err) for target '$TargetName'."
    }
    return $true
}

function Get-CredentialTargetName {
    param(
        [Parameter(Mandatory)][string]$UserName,
        [Parameter(Mandatory)][string]$ServerName
    )
    return "FladderCleanup:$UserName@$ServerName"
}

#endregion

#region Network helpers ------------------------------------------------------

function Resolve-NetworkException {
    <#
    Given an exception from Invoke-RestMethod, returns a friendly
    description of the likely cause. Used to make config/cert/network
    errors actionable instead of cryptic.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$ErrorRecord)

    $ex = $ErrorRecord.Exception
    $msg = $ex.Message

    # Walk inner exceptions to find the most specific message
    $deepest = $ex
    while ($deepest.InnerException) { $deepest = $deepest.InnerException }
    $deepMsg = $deepest.Message

    # Cert validation
    if ($msg -match 'Could not establish trust' -or
        $msg -match 'SSL/TLS' -or
        $deepMsg -match 'certificate' -or
        $deepMsg -match 'trust relationship') {
        return "TLS/certificate validation failed. If your Jellyfin uses a self-signed cert, set `"allowSelfSignedCert`": true in the config. Underlying error: $deepMsg"
    }

    # Connection refused / no listener
    if ($deepMsg -match 'No connection could be made' -or
        $deepMsg -match 'actively refused') {
        return "Connection refused. Check the URL/port in 'jellyfinUrl' (is the server running and listening on this port?). Underlying error: $deepMsg"
    }

    # DNS
    if ($deepMsg -match 'No such host is known' -or $deepMsg -match 'name resolution') {
        return "DNS lookup failed. The hostname in 'jellyfinUrl' could not be resolved. Underlying error: $deepMsg"
    }

    # Timeout
    if ($msg -match 'timed out' -or $deepMsg -match 'timed out' -or $deepMsg -match 'timeout') {
        return "Connection or read timed out. The server may be slow, unreachable, or speaking the wrong protocol (e.g., http vs https). Underlying error: $deepMsg"
    }

    # Protocol mismatch (http hitting https port or vice versa)
    if ($deepMsg -match 'underlying connection was closed' -or
        $deepMsg -match 'unexpected EOF' -or
        $deepMsg -match 'unexpected end of stream') {
        return "Protocol mismatch likely. Check whether 'jellyfinUrl' should be http vs https for this port. Underlying error: $deepMsg"
    }

    return $deepMsg
}

function Test-JellyfinReachable {
    <#
    Fast pre-flight check. Hits /System/Info/Public (unauthenticated endpoint).
    Returns $true if reachable, throws a friendly error if not.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [int]$TimeoutSec = 15
    )

    $uri = "$($BaseUrl.TrimEnd('/'))/System/Info/Public"
    Write-Log -Level DEBUG -Message "Pre-flight: GET $uri (timeout ${TimeoutSec}s)"

    try {
        $resp = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec $TimeoutSec -ErrorAction Stop
    } catch {
        $hint = Resolve-NetworkException -ErrorRecord $_
        throw "Cannot reach Jellyfin at '$BaseUrl'. $hint"
    }

    if (-not $resp.Id) {
        Write-Log -Level WARN -Message "Pre-flight reached server but response was unexpected: $($resp | ConvertTo-Json -Compress -Depth 3)"
    } else {
        Write-Log "Reached Jellyfin: $($resp.ServerName) (Version $($resp.Version))"
    }
    return $true
}

#endregion

#region Jellyfin auth & API --------------------------------------------------

function Invoke-JellyfinAuth {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][System.Security.SecureString]$Password,
        [int]$TimeoutSec = 30
    )

    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)
    try {
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }

    $deviceId = [guid]::NewGuid().ToString('N')
    $authHeader = "MediaBrowser Client=`"FladderCleanupScript`", Device=`"$($env:COMPUTERNAME)`", DeviceId=`"$deviceId`", Version=`"1.0.0`""

    $body = @{ Username = $Username; Pw = $plain } | ConvertTo-Json -Compress
    $plain = $null

    $uri = "$($BaseUrl.TrimEnd('/'))/Users/AuthenticateByName"

    try {
        $resp = Invoke-RestMethod -Uri $uri -Method Post -Body $body -ContentType 'application/json' -TimeoutSec $TimeoutSec -Headers @{
            'Authorization' = $authHeader
            'Accept'        = 'application/json'
        } -ErrorAction Stop
    } catch {
        $hint = Resolve-NetworkException -ErrorRecord $_
        # If the server returned a 401 with a body, give a friendlier message
        if ($_.Exception.Response) {
            try {
                $code = [int]$_.Exception.Response.StatusCode
                if ($code -eq 401) { throw "Authentication rejected (401): wrong username or password." }
            } catch {}
        }
        throw "Authentication failed: $hint"
    }

    if (-not $resp.AccessToken -or -not $resp.User -or -not $resp.User.Id) {
        throw "Authentication response missing AccessToken or User.Id."
    }

    return @{
        AccessToken = $resp.AccessToken
        UserId      = $resp.User.Id
    }
}

function Invoke-AuthInteractive {
    <#
    Prompts once for Jellyfin username + password and authenticates. On 401,
    re-prompts for password only (keeping the username) up to $MaxRetries
    more times. Returns the auth result extended with .Username for callers
    that want to display the entered credential.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [int]$TimeoutSec = 30,
        [int]$MaxRetries = 2
    )

    $jfUser = Read-Host "  Jellyfin username"
    $jfPass = Read-Host "  Jellyfin password" -AsSecureString

    $attempt = 0
    while ($true) {
        try {
            $result = Invoke-JellyfinAuth -BaseUrl $BaseUrl -Username $jfUser -Password $jfPass -TimeoutSec $TimeoutSec
            $result.Username = $jfUser
            return $result
        } catch {
            $msg = $_.Exception.Message
            if ($msg -match '401' -and $attempt -lt $MaxRetries) {
                $attempt++
                Write-Host "  $msg" -ForegroundColor Yellow
                Write-Host ("  Retry {0} of {1}: re-enter password." -f $attempt, $MaxRetries) -ForegroundColor Yellow
                $jfPass = Read-Host "  Jellyfin password" -AsSecureString
                continue
            }
            throw
        }
    }
}

function Invoke-JellyfinApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [Parameter(Mandatory)][string]$AccessToken,
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Query,
        [int]$TimeoutSec = 30
    )

    $uri = "$($BaseUrl.TrimEnd('/'))$Path"
    if ($Query) {
        $qs = ($Query.GetEnumerator() | ForEach-Object {
            "$([uri]::EscapeDataString($_.Key))=$([uri]::EscapeDataString([string]$_.Value))"
        }) -join '&'
        $uri = "$uri`?$qs"
    }

    $headers = @{
        'X-Emby-Token' = $AccessToken
        'Accept'       = 'application/json'
    }

    Write-Log -Level DEBUG -Message "GET $uri"

    try {
        return Invoke-RestMethod -Uri $uri -Headers $headers -Method Get -TimeoutSec $TimeoutSec -ErrorAction Stop
    } catch {
        $statusCode = $null
        if ($_.Exception.Response) {
            try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
        }
        if ($statusCode -eq 401) {
            throw "Token rejected (401). Re-run with -SetupCredential."
        }
        $hint = Resolve-NetworkException -ErrorRecord $_
        throw "Jellyfin API call failed for '$Path': $hint"
    }
}

function Get-JellyfinPlayedItems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [Parameter(Mandatory)][string]$AccessToken,
        [Parameter(Mandatory)][string]$UserId,
        [string]$LogUser,
        [int]$TimeoutSec = 30
    )

    Write-Log -User $LogUser "Querying Jellyfin for played episodes..."

    $params = @{
        Recursive        = $true
        IncludeItemTypes = 'Episode'
        Filters          = 'IsPlayed'
        Fields           = 'Tags,SeriesName,ParentId'
        Limit            = 10000
    }

    $result = Invoke-JellyfinApi -BaseUrl $BaseUrl -AccessToken $AccessToken `
        -Path "/Users/$UserId/Items" -Query $params -TimeoutSec $TimeoutSec

    $items = @{}
    foreach ($item in $result.Items) {
        $items[$item.Id] = [PSCustomObject]@{
            Id         = $item.Id
            Name       = $item.Name
            SeriesName = $item.SeriesName
            SeriesId   = $item.SeriesId
            Tags       = @($item.Tags)
        }
    }

    Write-Log -User $LogUser "Found $($items.Count) played episodes on server."
    return $items
}

function Get-JellyfinSeriesTags {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [Parameter(Mandatory)][string]$AccessToken,
        [Parameter(Mandatory)][string]$UserId,
        [Parameter(Mandatory)][string[]]$SeriesIds,
        [string]$LogUser,
        [int]$TimeoutSec = 30
    )

    $tags = @{}
    $unique = $SeriesIds | Where-Object { $_ } | Sort-Object -Unique
    foreach ($id in $unique) {
        try {
            $series = Invoke-JellyfinApi -BaseUrl $BaseUrl -AccessToken $AccessToken `
                -Path "/Users/$UserId/Items/$id" -TimeoutSec $TimeoutSec
            $tags[$id] = @($series.Tags)
        } catch {
            Write-Log -User $LogUser -Level WARN -Message "Failed to fetch tags for series $id`: $_"
            $tags[$id] = @()
        }
    }
    return $tags
}

#endregion

#region Filesystem ----------------------------------------------------------

function Get-FladderItemFolders {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$UserId,
        [string]$LogUser
    )

    $userRoot = Join-Path $Root $UserId
    if (-not (Test-Path -LiteralPath $userRoot)) {
        Write-Log -User $LogUser -Level WARN -Message "No Fladder sync folder for this user at '$userRoot'. Nothing to clean."
        return @{}
    }

    Write-Log -User $LogUser "Indexing Fladder sync folders under '$userRoot'..."

    $map = @{}
    $regex = '^[0-9a-f]{32}$'

    Get-ChildItem -LiteralPath $userRoot -Recurse -Directory -ErrorAction Stop | Where-Object {
        $_.Name -match $regex
    } | ForEach-Object {
        $map[$_.Name] = $_.FullName
    }

    Write-Log -User $LogUser "Indexed $($map.Count) item folders."
    return $map
}

function Test-FolderHasVideo {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $sizeBytes = (Get-ChildItem -LiteralPath $Path -File -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum).Sum
    return ($sizeBytes -gt 50MB)
}

function Remove-FladderItemContent {
    <#
    Removes the video, subtitle sidecars, TrickPlay/ and Chapters/ from a
    Fladder episode folder while keeping the folder, data.json, overlay.json,
    and images. Leaving the metadata avoids Fladder UI glitches; removing the
    heavy bits drops the folder below Test-FolderHasVideo's threshold so it
    won't be re-picked on the next run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$WhatIfMode,
        [string]$LogUser
    )

    $videoExts       = @('.mkv', '.mp4', '.avi', '.m4v', '.mov', '.ts', '.webm')
    $subtitleExts    = @('.srt', '.vtt', '.ass', '.ssa', '.sub')
    $subdirsToRemove = @('TrickPlay', 'Chapters')

    $targets = @()
    try {
        $targets += Get-ChildItem -LiteralPath $Path -File -ErrorAction Stop |
            Where-Object {
                $ext = $_.Extension.ToLowerInvariant()
                ($videoExts -contains $ext) -or ($subtitleExts -contains $ext)
            }

        foreach ($name in $subdirsToRemove) {
            $sub = Join-Path $Path $name
            if (Test-Path -LiteralPath $sub -PathType Container) {
                $targets += Get-Item -LiteralPath $sub -ErrorAction Stop
            }
        }
    } catch {
        Write-Log -User $LogUser -Level ERROR -Message "Failed to enumerate '$Path': $_"
        return $false
    }

    if ($targets.Count -eq 0) {
        Write-Log -User $LogUser -Level WARN -Message "Nothing to remove in '$Path' (no recognized video/subtitle/TrickPlay/Chapters)."
        return $true
    }

    $allOk = $true
    foreach ($t in $targets) {
        if ($WhatIfMode) {
            Write-Log -User $LogUser "  [DRYRUN] Would delete: $($t.FullName)"
            continue
        }
        try {
            Remove-Item -LiteralPath $t.FullName -Recurse -Force -ErrorAction Stop
            Write-Log -User $LogUser "  Deleted: $($t.FullName)"
        } catch {
            Write-Log -User $LogUser -Level ERROR -Message "  Failed to delete '$($t.FullName)': $_"
            $allOk = $false
        }
    }
    return $allOk
}

#endregion

#region Setup mode ----------------------------------------------------------

function Invoke-SetupCredential {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$TargetPairs
    )

    $timeout = [int](Get-ConfigValue -Config $Config -Key 'connectionTimeoutSec' -Default 15)

    $count = $TargetPairs.Count
    $idx = 0
    foreach ($pair in $TargetPairs) {
        $idx++
        $server = $pair.Server
        $u      = $pair.User
        $name = $u.name
        $expectedUserId = $u.userId
        $tag = "$name@$($server.name)"

        Write-Host ""
        Write-Host "[$idx/$count] $tag (configured userId: $expectedUserId)"

        $target = Get-CredentialTargetName -UserName $name -ServerName $server.name
        $existing = Get-CredentialEntry -TargetName $target
        if ($existing) {
            $resp = Read-Host "  Credential already exists for '$tag'. Overwrite? (y/N)"
            if ($resp -notmatch '^(y|yes)$') {
                Write-Host "  Skipped." -ForegroundColor DarkGray
                continue
            }
        }

        $jfUser = Read-Host "  Enter Jellyfin username for '$tag'"
        $jfPass = Read-Host "  Enter Jellyfin password for '$tag'" -AsSecureString

        Write-Host "  Authenticating to $($server.jellyfinUrl)..."
        try {
            $auth = Invoke-JellyfinAuth -BaseUrl $server.jellyfinUrl -Username $jfUser -Password $jfPass -TimeoutSec $timeout
        } catch {
            Write-Host "  $_" -ForegroundColor Red
            continue
        }

        if ($auth.UserId -ne $expectedUserId) {
            Write-Host "  WARNING: authenticated user GUID ($($auth.UserId)) does not match config userId ($expectedUserId)." -ForegroundColor Yellow
            $resp = Read-Host "  Continue anyway? (y/N)"
            if ($resp -notmatch '^(y|yes)$') {
                Write-Host "  Skipped." -ForegroundColor DarkGray
                continue
            }
        }

        try {
            Save-CredentialEntry -TargetName $target -UserField $auth.UserId -Secret $auth.AccessToken
            Write-Host "  Saved access token to Windows Credential Manager ($target)." -ForegroundColor Green
        } catch {
            Write-Host "  Failed to save credential: $_" -ForegroundColor Red
        }
    }

    Write-Host ""
    Write-Host "Setup complete. Run cleanup with: .\Invoke-FladderCleanup.ps1 -DryRun"
}

function Invoke-TokenRefresh {
    <#
    REFRESH SUBSTEPS — re-authenticate $User against $Server and overwrite
    the stored credential. Sets cert policy, pre-flights, prompts for creds
    (with retry-on-401), warns on userId mismatch, saves the credential.
    Does not modify the config file. Returns $true on success.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Server,
        [Parameter(Mandatory)]$User
    )

    $tag     = "$($User.name)@$($Server.name)"
    $timeout = [int](Get-ConfigValue -Config $Config -Key 'connectionTimeoutSec' -Default 15)

    Write-Host ""
    Write-Host "Refreshing token for $tag (URL: $($Server.jellyfinUrl))."

    $allowSelfSigned = [bool](Get-ConfigValue -Config $Server -Key 'allowSelfSignedCert' -Default $false)
    Set-CertValidationPolicy -AllowSelfSigned $allowSelfSigned

    try {
        Test-JellyfinReachable -BaseUrl $Server.jellyfinUrl -TimeoutSec $timeout | Out-Null
    } catch {
        Write-Host "  $_" -ForegroundColor Red
        return $false
    }

    try {
        $auth = Invoke-AuthInteractive -BaseUrl $Server.jellyfinUrl -TimeoutSec $timeout
    } catch {
        Write-Host "  $_" -ForegroundColor Red
        return $false
    }

    if ($auth.UserId -ne $User.userId) {
        Write-Host ("  Authenticated user GUID ({0}) does not match config ({1})." -f $auth.UserId, $User.userId) -ForegroundColor Yellow
        Write-Host  "  The user account may have been recreated server-side."
        $resp = Read-Host "  Continue? (y/N)"
        if ($resp -notmatch '^(y|yes)$') {
            Write-Host "  Aborted." -ForegroundColor DarkGray
            return $false
        }
    }

    $target = Get-CredentialTargetName -UserName $User.name -ServerName $Server.name
    try {
        Save-CredentialEntry -TargetName $target -UserField $auth.UserId -Secret $auth.AccessToken
    } catch {
        Write-Host "  Failed to save credential: $_" -ForegroundColor Red
        return $false
    }

    Write-Host ""
    Write-Host ("  ✓ Token refreshed for {0}" -f $tag) -ForegroundColor Green
    Write-Host  "  (No config changes were made.)"
    return $true
}

function Invoke-AddUser {
    [CmdletBinding()]
    param(
        $Config,
        [Parameter(Mandatory)][string]$ConfigPath,
        [switch]$ConfigMissing
    )

    $isBootstrap = $false

    if ($ConfigMissing) {
        # CASE 1: config file does not exist — bootstrap from scratch.
        $displayPath = try { [System.IO.Path]::GetFullPath($ConfigPath) } catch { $ConfigPath }
        Write-Host ""
        Write-Host ("No config file found at {0}." -f $displayPath)
        $resp = (Read-Host "Create a new config at this location? (Y/n)").Trim()
        if ($resp -ne '' -and $resp -notmatch '^(y|yes)$') {
            Write-Host "Cancelled. To use a different location, pass -ConfigPath <path> or create the file manually."
            return
        }
        $isBootstrap = $true
        $Config = [PSCustomObject][ordered]@{
            fladderSyncRoot       = 'C:\Fladder\Synced'
            logPath               = (Join-Path $PSScriptRoot 'cleanup.log')
            connectionTimeoutSec  = 15
            abortIfFladderRunning = $false
            servers               = @()
        }
    }
    elseif (-not $Config.servers -or @($Config.servers).Count -eq 0) {
        # CASE 2: config file exists but no servers configured.
        Write-Host ""
        Write-Host "Config file exists but has no servers configured."
        $resp = (Read-Host "Add one now? (Y/n)").Trim()
        if ($resp -ne '' -and $resp -notmatch '^(y|yes)$') {
            Write-Host "Cancelled."
            return
        }
        $isBootstrap = $true
        # Normalize servers to an empty array (handles missing or null).
        if (-not ($Config.PSObject.Properties.Name -contains 'servers')) {
            $Config | Add-Member -NotePropertyName servers -NotePropertyValue @() -Force
        } elseif ($null -eq $Config.servers) {
            $Config.servers = @()
        }
    }

    $timeout = [int](Get-ConfigValue -Config $Config -Key 'connectionTimeoutSec' -Default 15)

    $server      = $null
    $isNewServer = $false

    if ($isBootstrap) {
        Write-Host ""
        Write-Host "Adding the first server to the config."
        $modeChoice = '2'
    } else {
        Write-Host ""
        Write-Host "Add a Jellyfin user/server to the Fladder cleanup config."
        Write-Host ""
        Write-Host "  [1] Add a user to an existing server"
        Write-Host "  [2] Add a new server (with a first user)"
        Write-Host "  [3] Cancel"
        $modeChoice = (Read-Host "Choose").Trim()
    }

    if ($modeChoice -eq '1') {
        $server = Select-FromList -Items $Config.servers `
            -Display { param($s) "$($s.name) ($($s.jellyfinUrl))" } `
            -Prompt  "Select a server"
        if (-not $server) { Write-Host "Cancelled."; return }
    }
    elseif ($modeChoice -eq '2') {
        # Loop until we have a server (either freshly defined, or rendezvoused
        # onto an existing one when the user picks an in-use name).
        while (-not $server) {
            $newServerName = (Read-Host "New server name (lowercase, no spaces)").Trim()
            if (-not $newServerName) { Write-Host "Cancelled."; return }

            $existing = $Config.servers | Where-Object { $_.name -ieq $newServerName } | Select-Object -First 1
            if ($existing) {
                Write-Host ("Server '{0}' already exists with URL {1}. Add a new user to it instead? (Y/n)" -f $existing.name, $existing.jellyfinUrl)
                $resp = (Read-Host).Trim()
                if ($resp -eq '' -or $resp -match '^(y|yes)$') {
                    $server = $existing
                    break
                }
                continue
            }

            $urlInput = $null
            while (-not $urlInput) {
                $candidate = (Read-Host "Server URL (e.g. https://jellyfin.local:8920)").Trim().TrimEnd('/')
                if (-not $candidate) { Write-Host "Cancelled."; return }
                $uri = $null
                if ([uri]::TryCreate($candidate, [System.UriKind]::Absolute, [ref]$uri) -and
                    ($uri.Scheme -eq 'http' -or $uri.Scheme -eq 'https')) {
                    $urlInput = $candidate
                } else {
                    Write-Host "  Invalid URL. Must be an absolute http(s):// URL." -ForegroundColor Red
                }
            }

            $certResp = (Read-Host "Allow self-signed cert? (y/N)").Trim()
            $allowSelfSigned = ($certResp -match '^(y|yes)$')

            $server = [PSCustomObject][ordered]@{
                name                = $newServerName
                jellyfinUrl         = $urlInput
                allowSelfSignedCert = $allowSelfSigned
                users               = @()
            }
            $isNewServer = $true
        }
    }
    else {
        Write-Host "Cancelled."
        return
    }

    # Cert policy for the chosen server (process-wide for the rest of this run).
    $allowSelfSigned = [bool](Get-ConfigValue -Config $server -Key 'allowSelfSignedCert' -Default $false)
    Set-CertValidationPolicy -AllowSelfSigned $allowSelfSigned

    # Friendly user name + uniqueness loop (with sub-menu on collision).
    $friendlyName = $null
    while (-not $friendlyName) {
        $candidate = (Read-Host "Friendly user name for this entry (lowercase, no spaces)").Trim()
        if (-not $candidate) { Write-Host "Cancelled."; return }

        $existingUser = $server.users | Where-Object { $_.name -ieq $candidate } | Select-Object -First 1
        if (-not $existingUser) {
            $friendlyName = $candidate
            break
        }

        Write-Host ""
        Write-Host ("User '{0}' already exists on server '{1}'." -f $existingUser.name, $server.name)
        Write-Host ("  [1] Refresh credentials for {0}@{1} (re-authenticate, keep config entry)" -f $existingUser.name, $server.name)
        Write-Host  "  [2] Choose a different name for the new user"
        Write-Host  "  [3] Cancel"
        $sub = (Read-Host "Choose").Trim()
        if ($sub -eq '1') {
            # Hand off cleanly to the refresh flow — no config write.
            [void](Invoke-TokenRefresh -Config $Config -Server $server -User $existingUser)
            return
        }
        elseif ($sub -eq '2') {
            continue
        }
        else {
            Write-Host "Cancelled."
            return
        }
    }

    # Pre-flight against the chosen server.
    try {
        Test-JellyfinReachable -BaseUrl $server.jellyfinUrl -TimeoutSec $timeout | Out-Null
    } catch {
        Write-Host "  $_" -ForegroundColor Red
        return
    }

    try {
        $auth = Invoke-AuthInteractive -BaseUrl $server.jellyfinUrl -TimeoutSec $timeout
    } catch {
        Write-Host "  $_" -ForegroundColor Red
        return
    }

    $target = Get-CredentialTargetName -UserName $friendlyName -ServerName $server.name
    try {
        Save-CredentialEntry -TargetName $target -UserField $auth.UserId -Secret $auth.AccessToken
    } catch {
        Write-Host "  Failed to save credential: $_" -ForegroundColor Red
        return
    }

    # Build new user entry; mutate in-memory config.
    $newUser = [PSCustomObject][ordered]@{
        name      = $friendlyName
        userId    = $auth.UserId
        tagFilter = @()
    }
    if ($isNewServer) {
        $server.users   = @($newUser)
        $Config.servers = @($Config.servers) + @($server)
    } else {
        $server.users   = @($server.users) + @($newUser)
    }

    # Persist config with backup; round-trip and re-validate.
    $backupPath = $null
    try {
        $backupPath = Write-ConfigWithBackup -Config $Config -Path $ConfigPath
        $reread = Read-JsonConfig -Path $ConfigPath
        Test-ConfigValid -Config $reread
    } catch {
        Write-Host "  Config validation failed after write: $_" -ForegroundColor Red
        if ($backupPath -and (Test-Path -LiteralPath $backupPath)) {
            Copy-Item -LiteralPath $backupPath -Destination $ConfigPath -Force
            Write-Host ("  Restored config from {0}." -f $backupPath) -ForegroundColor Yellow
        }
        return
    }

    Write-Host ""
    Write-Host ("  ✓ Authenticated as '{0}' (userId: {1})" -f $auth.Username, $auth.UserId) -ForegroundColor Green
    Write-Host ("  ✓ Token saved to Credential Manager ({0})" -f $target)                   -ForegroundColor Green
    if ($backupPath -and (Test-Path -LiteralPath $backupPath)) {
        Write-Host ("  ✓ Config updated (backup at {0})" -f $backupPath)                    -ForegroundColor Green
    } else {
        Write-Host ("  ✓ Config created at {0}" -f $ConfigPath)                             -ForegroundColor Green
    }
}

function Invoke-RefreshToken {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [string]$ServerNameFilter,
        [string]$UserNameFilter
    )

    $allPairs = @()
    foreach ($s in $Config.servers) {
        foreach ($u in $s.users) {
            $allPairs += [PSCustomObject]@{ Server = $s; User = $u }
        }
    }

    $hasServer = -not [string]::IsNullOrWhiteSpace($ServerNameFilter)
    $hasUser   = -not [string]::IsNullOrWhiteSpace($UserNameFilter)

    if ($hasServer -xor $hasUser) {
        Write-Host "-RefreshToken requires both -UserName and -ServerName, or neither for interactive selection." -ForegroundColor Red
        return $false
    }

    $target = $null
    if ($hasServer -and $hasUser) {
        $target = $allPairs | Where-Object {
            $_.Server.name -ieq $ServerNameFilter -and $_.User.name -ieq $UserNameFilter
        } | Select-Object -First 1
        if (-not $target) {
            Write-Host ("No configured user '{0}' on server '{1}'." -f $UserNameFilter, $ServerNameFilter) -ForegroundColor Red
            Write-Host "Configured (user, server) combos:"
            foreach ($p in ($allPairs | Sort-Object @{Expression={$_.Server.name}}, @{Expression={$_.User.name}})) {
                Write-Host ("  - {0}@{1}" -f $p.User.name, $p.Server.name)
            }
            return $false
        }
    } else {
        if ($allPairs.Count -eq 0) {
            Write-Host "No configured users yet. Use -AddUser to add one." -ForegroundColor Yellow
            return $false
        }
        $sorted = $allPairs | Sort-Object @{Expression={$_.Server.name}}, @{Expression={$_.User.name}}
        $target = Select-FromList -Items $sorted `
            -Display { param($p) ('{0}@{1}    ({2})' -f $p.User.name, $p.Server.name, $p.Server.jellyfinUrl) } `
            -Prompt  "Select a user@server to refresh"
        if (-not $target) {
            Write-Host "Cancelled."
            return $false
        }
    }

    return (Invoke-TokenRefresh -Config $Config -Server $target.Server -User $target.User)
}

#endregion

#region Future hooks --------------------------------------------------------

function Add-FladderDownload {
    <#
    Placeholder for future "auto-download new unwatched" functionality.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$User, [Parameter(Mandatory)]$Config)

    Write-Log -User $User.name -Level DEBUG -Message "Add-FladderDownload not implemented (placeholder)."
}

#endregion

#region Per-user cleanup ----------------------------------------------------

function Invoke-CleanupForUser {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Server,
        [Parameter(Mandatory)]$User,
        [switch]$DryRunMode
    )

    $logTag  = "$($User.name)@$($Server.name)"
    $timeout = [int](Get-ConfigValue -Config $Config -Key 'connectionTimeoutSec' -Default 15)

    # Load credential
    $target = Get-CredentialTargetName -UserName $User.name -ServerName $Server.name
    $cred = Get-CredentialEntry -TargetName $target
    if (-not $cred) {
        Write-Log -User $logTag -Level ERROR -Message "No saved credential. Run: .\Invoke-FladderCleanup.ps1 -SetupCredential -ServerName $($Server.name) -UserName $($User.name)"
        return
    }

    $accessToken = $cred.Secret
    $userId = $cred.UserField
    if ($userId -ne $User.userId) {
        Write-Log -User $logTag -Level WARN -Message "Stored userId ($userId) does not match config ($($User.userId)); using stored value from credential."
    }

    # Tag filter
    $tagFilter = @()
    if ($User.PSObject.Properties.Name -contains 'tagFilter') {
        $tagFilter = @($User.tagFilter | Where-Object { $_ })
    }
    if ($tagFilter.Count -gt 0) {
        Write-Log -User $logTag "Tag filter active: $($tagFilter -join ', ')"
    } else {
        Write-Log -User $logTag "No tag filter; will clean any watched episode that's downloaded."
    }

    # Index local folders
    try {
        $localFolders = Get-FladderItemFolders -Root $Config.fladderSyncRoot -UserId $userId -LogUser $logTag
    } catch {
        Write-Log -User $logTag -Level ERROR -Message "Failed to index sync folders: $_"
        return
    }
    if ($localFolders.Count -eq 0) {
        return
    }

    # Get played items
    try {
        $played = Get-JellyfinPlayedItems -BaseUrl $Server.jellyfinUrl -AccessToken $accessToken `
            -UserId $userId -LogUser $logTag -TimeoutSec $timeout
    } catch {
        Write-Log -User $logTag -Level ERROR -Message $_.Exception.Message
        return
    }

    # Apply tag filter
    if ($tagFilter.Count -gt 0) {
        $seriesIds = @($played.Values.SeriesId | Where-Object { $_ })
        $seriesTags = Get-JellyfinSeriesTags -BaseUrl $Server.jellyfinUrl -AccessToken $accessToken `
            -UserId $userId -SeriesIds $seriesIds -LogUser $logTag -TimeoutSec $timeout

        $filtered = @{}
        foreach ($id in $played.Keys) {
            $item = $played[$id]
            $sTags = if ($item.SeriesId -and $seriesTags.ContainsKey($item.SeriesId)) { $seriesTags[$item.SeriesId] } else { @() }
            foreach ($t in $tagFilter) {
                if ($sTags -contains $t) { $filtered[$id] = $item; break }
            }
        }
        Write-Log -User $logTag "Tag filter retained $($filtered.Count) of $($played.Count) played items."
        $played = $filtered
    }

    # Build candidate list
    $candidates = @()
    foreach ($id in $played.Keys) {
        if ($localFolders.ContainsKey($id)) {
            $folder = $localFolders[$id]
            if (Test-FolderHasVideo -Path $folder) {
                $candidates += [PSCustomObject]@{
                    Id         = $id
                    Name       = $played[$id].Name
                    SeriesName = $played[$id].SeriesName
                    Path       = $folder
                }
            } else {
                Write-Log -User $logTag -Level DEBUG -Message "Skipping metadata-only folder for $($played[$id].SeriesName) - $($played[$id].Name) ($id)"
            }
        }
    }

    Write-Log -User $logTag "Found $($candidates.Count) watched episodes with downloaded video to clean up."

    # Delete
    $deleted = 0
    $failed = 0
    foreach ($item in $candidates) {
        $label = "{0} - {1} ({2})" -f $item.SeriesName, $item.Name, $item.Id
        Write-Log -User $logTag "Cleaning up: $label"
        $ok = Remove-FladderItemContent -Path $item.Path -WhatIfMode:$DryRunMode -LogUser $logTag
        if ($ok) { $deleted++ } else { $failed++ }
    }

    if ($DryRunMode) {
        Write-Log -User $logTag "DRY RUN complete. Would have deleted $deleted items."
    } else {
        Write-Log -User $logTag "Cleanup complete. Deleted $deleted items. Failed: $failed."
    }
}

#endregion

#region Main ----------------------------------------------------------------

# Load config (raw — migration check happens before validation). Missing
# files defer to -AddUser (Case 1 bootstrap); other modes still error out.
$script:Config        = $null
$script:ConfigMissing = $false
if (Test-Path -LiteralPath $ConfigPath) {
    try {
        $script:Config = Read-JsonConfig -Path $ConfigPath
    } catch {
        Write-Host "Config error: $_" -ForegroundColor Red
        exit 1
    }
} else {
    if (-not $AddUser) {
        Write-Host ("Config error: Config file not found: {0}" -f $ConfigPath) -ForegroundColor Red
        exit 1
    }
    $script:ConfigMissing = $true
}

# Migration: legacy single-server shape -> multi-server. Writes a candidate
# file next to the original; does not modify the live config.
if ($script:Config -and (Test-NeedsMigration -Config $script:Config)) {
    try {
        $migratedPath = Write-MigratedConfig -Config $script:Config -OriginalPath $ConfigPath
    } catch {
        Write-Host "Config migration failed: $_" -ForegroundColor Red
        exit 1
    }

    Write-Host ""
    Write-Host "Config format change detected" -ForegroundColor Yellow
    Write-Host "------------------------------" -ForegroundColor Yellow
    Write-Host "Your config uses the old single-server shape (top-level 'jellyfinUrl', no 'servers' array)."
    Write-Host "The script now requires a multi-server shape - see fladder-cleanup.config.sample.json."
    Write-Host ""
    Write-Host "A migrated version has been written to:"
    Write-Host "  $migratedPath" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Next steps:"
    Write-Host "  1. Review the migrated file (your existing users were placed under a server named 'default')."
    Write-Host "  2. Rename it to: $ConfigPath"
    Write-Host "  3. Re-run -SetupCredential to re-establish credentials under the new"
    Write-Host "     'FladderCleanup:<user>@<server>' naming. Old entries (FladderCleanup:<user>) become"
    Write-Host "     orphans; remove them manually from Credential Manager if desired."
    Write-Host ""
    exit 2
}

if ($script:Config) {
    try {
        Test-ConfigValid -Config $script:Config -AllowEmptyServers:$AddUser
    } catch {
        Write-Host "Config error: $_" -ForegroundColor Red
        exit 1
    }
}

# Set up logging
$script:LogPath = if ($script:Config -and
        ($script:Config.PSObject.Properties.Name -contains 'logPath') -and
        $script:Config.logPath) {
    $script:Config.logPath
} else {
    Join-Path $PSScriptRoot 'cleanup.log'
}
$logDir = Split-Path -Parent $script:LogPath
if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}

# Mode flags are mutually exclusive.
$modeFlagNames = @()
if ($SetupCredential) { $modeFlagNames += '-SetupCredential' }
if ($AddUser)         { $modeFlagNames += '-AddUser' }
if ($RefreshToken)    { $modeFlagNames += '-RefreshToken' }
if ($modeFlagNames.Count -gt 1) {
    Write-Host ("Error: {0} are mutually exclusive." -f ($modeFlagNames -join ', ')) -ForegroundColor Red
    exit 1
}

# Add-user mode: handle entirely here (does not go through target-pair resolution).
if ($AddUser) {
    Invoke-AddUser -Config $script:Config -ConfigPath $ConfigPath -ConfigMissing:$script:ConfigMissing
    exit 0
}

# Refresh-token mode: resolves its own target.
if ($RefreshToken) {
    $ok = Invoke-RefreshToken -Config $script:Config `
        -ServerNameFilter $ServerName -UserNameFilter $UserName
    if (-not $ok) { exit 1 }
    exit 0
}

# Resolve target (server, user) pairs based on -ServerName / -UserName filters
$targetPairs = @()
foreach ($srv in $script:Config.servers) {
    if ($ServerName -and $srv.name -ne $ServerName) { continue }
    foreach ($u in $srv.users) {
        if ($UserName -and $u.name -ne $UserName) { continue }
        $targetPairs += @{ Server = $srv; User = $u }
    }
}

if ($targetPairs.Count -eq 0) {
    Write-Host "No matching (server, user) pair." -ForegroundColor Red
    if ($ServerName -and $UserName) {
        Write-Host "  -ServerName '$ServerName' -UserName '$UserName' did not match anything in config."
    } elseif ($ServerName) {
        Write-Host "  -ServerName '$ServerName' did not match any configured server. Configured servers:"
        $script:Config.servers | ForEach-Object { Write-Host "    - $($_.name)" }
    } elseif ($UserName) {
        Write-Host "  -UserName '$UserName' did not match any user across servers."
    }
    exit 1
}

# Apply TLS / cert policy. ServerCertificateValidationCallback is process-wide,
# so if any TARGETED server has allowSelfSignedCert=true we install the bypass
# for the whole script run. See README "Self-signed certificates" for caveat.
$targetServers = $targetPairs | ForEach-Object { $_.Server } | Sort-Object -Property name -Unique
$matching = @($targetServers | Where-Object {
    $_.PSObject.Properties.Name -contains 'allowSelfSignedCert' -and [bool]$_.allowSelfSignedCert
})
Set-CertValidationPolicy -AllowSelfSigned ($matching.Count -gt 0)

# Pre-flight: confirm each targeted Jellyfin server is reachable. A failure
# disqualifies that server's users for this run but doesn't abort the others.
$preflightTimeout  = [int](Get-ConfigValue -Config $script:Config -Key 'connectionTimeoutSec' -Default 15)
$reachableServers  = New-Object System.Collections.Generic.HashSet[string] ([System.StringComparer]::OrdinalIgnoreCase)
$preflightFailed   = $false
foreach ($srv in $targetServers) {
    try {
        Test-JellyfinReachable -BaseUrl $srv.jellyfinUrl -TimeoutSec $preflightTimeout | Out-Null
        [void]$reachableServers.Add($srv.name)
    } catch {
        $preflightFailed = $true
        Write-Log -Level ERROR -Message "Pre-flight failed for server '$($srv.name)' ($($srv.jellyfinUrl)): $($_.Exception.Message)"
        Write-Host ""
        Write-Host "Pre-flight failed for server '$($srv.name)': $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "  Skipping all users on this server."
    }
}

if ($reachableServers.Count -eq 0) {
    Write-Host ""
    Write-Host "No targeted servers were reachable; nothing to do." -ForegroundColor Red
    exit 1
}

$targetPairs = @($targetPairs | Where-Object { $reachableServers.Contains($_.Server.name) })

# Setup mode
if ($SetupCredential) {
    Write-Host "Setting up credentials for $($targetPairs.Count) (server, user) pair(s) defined in config."
    Invoke-SetupCredential -Config $script:Config -TargetPairs $targetPairs
    if ($preflightFailed) { exit 1 }
    exit 0
}

# Cleanup mode
$pairLabels = ($targetPairs | ForEach-Object { "$($_.User.name)@$($_.Server.name)" }) -join ','
Write-Log "============================================================"
Write-Log "Fladder cleanup starting (DryRun=$DryRun, Targets=$pairLabels)"
Write-Log "Config: $ConfigPath"
Write-Log "Sync root: $($script:Config.fladderSyncRoot)"

# Detect Fladder running. Dry-runs ignore the prompt (they touch nothing);
# real runs prompt unless abortIfFladderRunning=true, which aborts immediately.
$fladderProc = Get-Process -Name 'fladder' -ErrorAction SilentlyContinue
if ($fladderProc) {
    $pidList = $fladderProc.Id -join ','
    Write-Log -Level WARN -Message "Fladder is currently running (PID $pidList)."

    if ($DryRun) {
        Write-Log -Level WARN -Message "Dry-run: continuing without prompt (no files will be touched)."
    } else {
        $abortIfRunning = [bool](Get-ConfigValue -Config $script:Config -Key 'abortIfFladderRunning' -Default $false)
        if ($abortIfRunning) {
            Write-Log "abortIfFladderRunning=true; aborting cleanup. Close Fladder and re-run."
            exit 0
        }

        $resp = Read-Host "Fladder is currently running. Continue anyway? (y/N)"
        if ($resp -notmatch '^(y|yes)$') {
            Write-Log "User declined to continue with Fladder running. Aborting."
            exit 0
        }
        Write-Log "User confirmed continuation with Fladder running."
    }
}

foreach ($pair in $targetPairs) {
    Invoke-CleanupForUser -Config $script:Config -Server $pair.Server -User $pair.User -DryRunMode:$DryRun
}

Write-Log "============================================================"
Write-Log "All targets processed."
if ($preflightFailed) { exit 1 }

#endregion
