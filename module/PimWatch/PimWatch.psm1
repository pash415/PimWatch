#Requires -Version 7.0
<#
  PimWatch: shows and manages your just-in-time PIM roles in one view, covering:
    - Azure resource roles (ARM): every subscription and management group, in one call
    - Entra directory roles (Microsoft Graph)
    - PIM for Groups (Microsoft Graph)

  Design rules:
    - It never renews anything silently. You get a desktop alert and renew with one key.
    - Connect-Pim keeps the Az and Graph sign-ins scoped to the PowerShell process, so no token cache
      is written to disk. The module writes only a status cache (role/scope names and end times) for
      the prompt segment and an activation log, both readable by the owner only.
    - It asks for confirmation before activating more than one role or any Entra role (-Force skips this).
      Justification is typed each time, or set per bundle item; there's no global default.
    - A surface whose module or connection is missing is skipped with a note, not treated as a failure.
#>

$script:Api       = '2020-10-01'
$script:Arm       = 'https://management.azure.com'
$script:Graph     = 'https://graph.microsoft.com/v1.0'
$script:Dir       = Join-Path $HOME '.pimwatch'
$script:CachePath = Join-Path $script:Dir 'status.json'
$script:LogPath   = Join-Path $script:Dir 'activations.csv'
$script:PolicyCache = @{}
$script:NoExpand    = @{}      # endpoints that rejected $expand during this session
$script:MeId        = $null
$script:NoPrompt    = $false
$script:LastError   = $null
$script:GraphScopes = @(
    'RoleEligibilitySchedule.Read.Directory'
    'RoleAssignmentSchedule.ReadWrite.Directory'
    'RoleManagementPolicy.Read.Directory'
    'PrivilegedEligibilitySchedule.Read.AzureADGroup'
    'PrivilegedAssignmentSchedule.ReadWrite.AzureADGroup'
    'RoleManagementPolicy.Read.AzureADGroup'
)
New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
if (-not $IsWindows) { & chmod 700 $script:Dir 2>$null }

#region helpers ---------------------------------------------------------------

function Protect-File([string]$Path) { if (-not $IsWindows -and (Test-Path $Path)) { & chmod 600 $Path 2>$null } }

function Get-PimConfig {
    $cfg = @{
        TicketSystem    = ''
        DefaultDuration = 'PT4H'
        WarnMinutes     = 15
        Surfaces        = @('ARM', 'Entra', 'Group')
        Cache           = $true
        Bundles         = @{}
    }
    $path = Join-Path $script:Dir 'config.json'
    if (Test-Path $path) {
        $j = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable
        foreach ($k in $j.Keys) { $cfg[$k] = $j[$k] }
    }
    $cfg
}

function ConvertTo-Local($v) {
    if (-not $v) { return $null }
    if ($v -is [datetime]) { return $v.ToLocalTime() }
    [datetimeoffset]::Parse("$v", [cultureinfo]::InvariantCulture).LocalDateTime
}

function ConvertTo-IsoDuration([timespan]$t) { [System.Xml.XmlConvert]::ToString($t) }

function Resolve-Duration([string]$d) {
    if (-not $d) { return $null }
    $d = $d.Trim()
    if ($d -ieq 'max') { return $null }
    if ($d -match '^\d+(\.\d+)?[hHmM]$') { $d = $d.ToLowerInvariant() }
    if ($d -match '^\d+(\.\d+)?h$') { return [timespan]::FromHours([double]$d.TrimEnd('h')) }   # shorthand: 4h, 1.5h
    if ($d -match '^\d+m$')         { return [timespan]::FromMinutes([double]$d.TrimEnd('m')) }
    [System.Xml.XmlConvert]::ToTimeSpan($d)                                                       # ISO 8601: PT4H
}

function Format-Left($m) {
    if ($null -eq $m) { return '' }
    if ($m -lt 0) { return '0:00' }
    '{0}:{1:00}' -f [math]::Floor($m / 60), ($m % 60)
}

function Get-ErrorText($err) {
    $msg = "$($err.Exception.Message)"
    if ($err.ErrorDetails -and $err.ErrorDetails.Message) { $msg = $err.ErrorDetails.Message }
    try { $j = $msg | ConvertFrom-Json -ErrorAction Stop; if ($j.error.message) { $msg = $j.error.message } } catch {}
    if ($msg -match 'MfaRule|AcrsValidation|claims|authentication context|step-?up') {
        $msg += "`n    → This role needs fresh MFA or an auth context. Reconnect (Connect-Pim) and try again, or activate it once in the portal."
    }
    $msg
}

function Test-Graph {
    if (-not (Get-Command Get-MgContext -ErrorAction SilentlyContinue)) { return $false }
    [bool](Get-MgContext)
}

function Test-Az {
    if (-not (Get-Command Get-AzContext -ErrorAction SilentlyContinue)) { return $false }
    [bool](Get-AzContext -ErrorAction SilentlyContinue)
}

function Invoke-Arm([string]$Method, [string]$Uri, $Body) {
    $p = @{ Method = $Method; Uri = $Uri }
    if ($null -ne $Body) { $p.Payload = $Body | ConvertTo-Json -Depth 10 }
    $r = Invoke-AzRestMethod @p
    $content = $null
    if ($r.Content) { try { $content = $r.Content | ConvertFrom-Json } catch {} }
    if ($r.StatusCode -ge 300) {
        $m = if ($content.error.message) { $content.error.message } else { $r.Content }
        throw "ARM $($r.StatusCode): $m"
    }
    $content
}

function Get-ArmPagedAt([string]$Scope, [string]$Kind) {
    $uri = "$script:Arm$Scope/providers/Microsoft.Authorization/$Kind`?api-version=$script:Api&`$filter=asTarget()"
    while ($uri) {
        $j = Invoke-Arm GET $uri
        $j.value
        $uri = $j.nextLink
    }
}

$script:ArmRootOk = $true
function Get-ArmPaged([string]$Kind) {
    # Tenant root returns every scope in one call. That's undocumented, so if it's refused,
    # loop the subscriptions instead (and remember that for the session)
    if ($script:ArmRootOk) {
        try { return @(Get-ArmPagedAt '' $Kind) }
        catch { Write-Verbose "Tenant-root asTarget() refused, looping subscriptions: $_"; $script:ArmRootOk = $false }
    }
    $seen = @{}
    foreach ($s in Get-AzSubscription -TenantId (Get-AzContext).Tenant.Id -WarningAction SilentlyContinue) {
        foreach ($i in @(Get-ArmPagedAt "/subscriptions/$($s.Id)" $Kind)) {
            if (-not $seen.ContainsKey($i.id)) { $seen[$i.id] = $true; $i }   # MG-level items repeat per sub
        }
    }
}

function Get-GraphPaged([string]$Uri) {
    while ($Uri) {
        $j = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        $j.value
        $Uri = $j.'@odata.nextLink'
    }
}

function Get-GraphExpanded([string]$Uri, [string]$Expand) {
    # Try $expand for display names first; if the endpoint refuses it, fall back to plain ids
    # (remembered per session, so a refusal costs only one failed call)
    if (-not $script:NoExpand.ContainsKey($Uri)) {
        try { return @(Get-GraphPaged "$Uri`?`$expand=$Expand") }
        catch { Write-Verbose "expand=$Expand refused, falling back: $_"; $script:NoExpand[$Uri] = $true }
    }
    @(Get-GraphPaged $Uri)
}

$script:GroupNames = @{}
function Get-GroupName([string]$Id) {
    if (-not $script:GroupNames.ContainsKey($Id)) {
        $n = $Id
        try { $n = (Invoke-MgGraphRequest -Method GET -Uri "$script:Graph/groups/$Id`?`$select=displayName" -OutputType PSObject).displayName } catch {}
        $script:GroupNames[$Id] = $n
    }
    $script:GroupNames[$Id]
}

function Get-MeId {
    # The signed-in user's object id. Eligibility inherited through a group carries the GROUP's id as principalId,
    # so requests must always send the user's own id
    if ($script:MeId) { return $script:MeId }
    if (Test-Graph) { try { $script:MeId = (Invoke-MgGraphRequest -Method GET -Uri "$script:Graph/me?`$select=id" -OutputType PSObject).id } catch {} }
    if (-not $script:MeId -and (Get-Command Get-AzADUser -ErrorAction SilentlyContinue)) { try { $script:MeId = (Get-AzADUser -SignedIn).Id } catch {} }
    if (-not $script:MeId) {
        $h = (Get-AzContext).Account.ExtendedProperties['HomeAccountId']
        if ($h) { $script:MeId = $h.Split('.')[0] }
    }
    if (-not $script:MeId) { throw 'Could not determine your user object id. Run Connect-Pim.' }
    $script:MeId
}

function New-PimRow {
    param($Surface, $Role, $Scope, $ScopeType, [bool]$Active, $End, [hashtable]$Ctx)
    $min = if ($Active -and $End) { [int][math]::Floor(($End - (Get-Date)).TotalMinutes) } else { $null }
    [pscustomobject]@{
        PSTypeName  = 'PimWatch.Role'
        Surface     = $Surface
        Active      = $Active
        MinutesLeft = $min
        Left        = Format-Left $min
        End         = $End
        Role        = $Role
        Scope       = $Scope
        ScopeType   = $ScopeType
        Ctx         = $Ctx
    }
}

#endregion

#region surfaces --------------------------------------------------------------

function Get-ArmRows {
    $active = @(Get-ArmPaged 'roleAssignmentScheduleInstances' | Where-Object { $_.properties.assignmentType -eq 'Activated' })
    $byLink = @{}; $byKey = @{}
    foreach ($a in $active) {
        $p = $a.properties
        if ($p.linkedRoleEligibilityScheduleId) { $byLink[$p.linkedRoleEligibilityScheduleId.ToLowerInvariant()] = $p }
        $byKey["$(($p.roleDefinitionId -split '/')[-1])|$($p.scope.ToLowerInvariant())"] = $p
    }
    foreach ($e in Get-ArmPaged 'roleEligibilityScheduleInstances') {
        $p = $e.properties
        $a = $null
        if ($p.roleEligibilityScheduleId) { $a = $byLink[$p.roleEligibilityScheduleId.ToLowerInvariant()] }
        if (-not $a) { $a = $byKey["$(($p.roleDefinitionId -split '/')[-1])|$($p.scope.ToLowerInvariant())"] }
        New-PimRow -Surface 'ARM' -Role $p.expandedProperties.roleDefinition.displayName `
            -Scope $p.expandedProperties.scope.displayName -ScopeType $p.expandedProperties.scope.type `
            -Active ([bool]$a) -End $(if ($a) { ConvertTo-Local $a.endDateTime }) -Ctx @{
                Scope                 = $p.scope
                RoleDefinitionId      = $p.roleDefinitionId
                PrincipalId           = $p.principalId
                EligibilityScheduleId = $p.roleEligibilityScheduleId
            }
    }
}

function Get-EntraRows {
    $base   = "$script:Graph/roleManagement/directory"
    $active = @(Get-GraphExpanded "$base/roleAssignmentScheduleInstances/filterByCurrentUser(on='principal')" 'roleDefinition' |
                Where-Object { $_.assignmentType -eq 'Activated' })
    $byKey = @{}
    foreach ($a in $active) { $byKey["$($a.roleDefinitionId)|$($a.directoryScopeId)"] = $a }
    foreach ($e in Get-GraphExpanded "$base/roleEligibilityScheduleInstances/filterByCurrentUser(on='principal')" 'roleDefinition') {
        $a = $byKey["$($e.roleDefinitionId)|$($e.directoryScopeId)"]
        $name = if ($e.roleDefinition.displayName) { $e.roleDefinition.displayName } else { $e.roleDefinitionId }
        $scope = if ($e.directoryScopeId -eq '/') { 'Directory' } else { $e.directoryScopeId }
        New-PimRow -Surface 'Entra' -Role $name -Scope $scope -ScopeType 'tenant' `
            -Active ([bool]$a) -End $(if ($a) { ConvertTo-Local $a.endDateTime }) -Ctx @{
                PrincipalId      = $e.principalId
                RoleDefinitionId = $e.roleDefinitionId
                DirectoryScopeId = $e.directoryScopeId
            }
    }
}

function Get-GroupRows {
    $base   = "$script:Graph/identityGovernance/privilegedAccess/group"
    $active = @(Get-GraphExpanded "$base/assignmentScheduleInstances/filterByCurrentUser(on='principal')" 'group' |
                Where-Object { $_.assignmentType -eq 'activated' })
    $byKey = @{}
    foreach ($a in $active) { $byKey["$($a.groupId)|$($a.accessId)"] = $a }
    foreach ($e in Get-GraphExpanded "$base/eligibilityScheduleInstances/filterByCurrentUser(on='principal')" 'group') {
        $a = $byKey["$($e.groupId)|$($e.accessId)"]
        $name = if ($e.group.displayName) { $e.group.displayName } else { Get-GroupName $e.groupId }
        $roleName = if ($e.accessId -eq 'owner') { 'Group owner' } else { 'Group member' }
        New-PimRow -Surface 'Group' -Role $roleName -Scope $name -ScopeType 'group' `
            -Active ([bool]$a) -End $(if ($a) { ConvertTo-Local $a.endDateTime }) -Ctx @{
                PrincipalId = $e.principalId
                GroupId     = $e.groupId
                AccessId    = $e.accessId
            }
    }
}

#endregion

#region policy ----------------------------------------------------------------

function Read-PolicyRules($rules) {
    $out = @{ MaxDuration = $null; RequiresTicket = $false; RequiresMfa = $false; RequiresJustification = $false; RequiresApproval = $false }
    foreach ($r in $rules) {
        switch ($r.id) {
            'Expiration_EndUser_Assignment' { if ($r.maximumDuration) { $out.MaxDuration = [System.Xml.XmlConvert]::ToTimeSpan($r.maximumDuration) } }
            'Enablement_EndUser_Assignment' {
                $out.RequiresTicket        = $r.enabledRules -contains 'Ticketing'
                $out.RequiresMfa           = $r.enabledRules -contains 'MultiFactorAuthentication'
                $out.RequiresJustification = $r.enabledRules -contains 'Justification'
            }
            'Approval_EndUser_Assignment'   { $out.RequiresApproval = [bool]$r.setting.isApprovalRequired }
        }
    }
    $out
}

function Get-PimPolicy($Row) {
    # Best effort: if the policy can't be read, return $null and let the defaults apply
    $c = $Row.Ctx
    $key = switch ($Row.Surface) {
        'ARM'   { "arm|$($c.Scope)|$($c.RoleDefinitionId)" }
        'Entra' { "entra|$($c.DirectoryScopeId)|$($c.RoleDefinitionId)" }
        'Group' { "group|$($c.GroupId)|$($c.AccessId)" }
    }
    if ($script:PolicyCache.ContainsKey($key)) { return $script:PolicyCache[$key] }
    $policy = $null
    try {
        switch ($Row.Surface) {
            'ARM' {
                $f = [uri]::EscapeDataString("roleDefinitionId eq '$($c.RoleDefinitionId)'")
                $j = Invoke-Arm GET "$script:Arm$($c.Scope)/providers/Microsoft.Authorization/roleManagementPolicyAssignments?api-version=$script:Api&`$filter=$f"
                # $filter isn't documented on this API, so match the role client-side rather than trusting value[0]
                $guid = ($c.RoleDefinitionId -split '/')[-1]
                $hit = @($j.value | Where-Object { ($_.properties.roleDefinitionId -split '/')[-1] -eq $guid }) | Select-Object -First 1
                if ($hit) { $policy = Read-PolicyRules $hit.properties.effectiveRules }
            }
            { $_ -in 'Entra', 'Group' } {
                $f = if ($Row.Surface -eq 'Entra') {
                    # Directory-role policies exist only at '/', including for roles scoped to an administrative unit
                    "scopeId eq '/' and scopeType eq 'DirectoryRole' and roleDefinitionId eq '$($c.RoleDefinitionId)'"
                } else {
                    "scopeId eq '$($c.GroupId)' and scopeType eq 'Group' and roleDefinitionId eq '$($c.AccessId)'"
                }
                $uri = "$script:Graph/policies/roleManagementPolicyAssignments?`$filter=$([uri]::EscapeDataString($f))&`$expand=policy(`$expand=rules)"
                $j = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType PSObject
                if ($j.value) { $policy = Read-PolicyRules $j.value[0].policy.rules }
            }
        }
    } catch { Write-Verbose "Policy lookup failed for $($Row.Role) @ $($Row.Scope): $_" }
    $script:PolicyCache[$key] = $policy
    $policy
}

#endregion

#region requests --------------------------------------------------------------

function Write-PimLog($Action, $Row, $Duration, $Justification, $Result) {
    [pscustomobject]@{
        Timestamp     = (Get-Date).ToString('s')
        Action        = $Action
        Surface       = $Row.Surface
        Role          = $Row.Role
        Scope         = $Row.Scope
        Duration      = $Duration
        Justification = $Justification
        Result        = $Result
    } | Export-Csv -Path $script:LogPath -Append -NoTypeInformation
    Protect-File $script:LogPath
}

function Invoke-PimRequest {
    param($Row, [ValidateSet('Activate', 'Deactivate')][string]$Action, [timespan]$Duration, [string]$Justification, [string]$Ticket)
    $c   = $Row.Ctx
    $iso = if ($Action -eq 'Activate') { ConvertTo-IsoDuration $Duration } else { '' }
    $sched = @{ startDateTime = (Get-Date).ToUniversalTime().ToString('o'); expiration = @{ type = 'AfterDuration'; duration = $iso } }
    $ticketInfo = $null
    if ($Ticket) {
        $ticketInfo = @{ ticketNumber = $Ticket }
        $ts = (Get-PimConfig).TicketSystem
        if ($ts) { $ticketInfo.ticketSystem = $ts }
    }
    try {
        switch ($Row.Surface) {
            'ARM' {
                $props = @{
                    principalId      = (Get-MeId)
                    roleDefinitionId = $c.RoleDefinitionId
                    requestType      = if ($Action -eq 'Activate') { 'SelfActivate' } else { 'SelfDeactivate' }
                    justification    = $Justification
                }
                if ($Action -eq 'Activate') {
                    $props.linkedRoleEligibilityScheduleId = $c.EligibilityScheduleId
                    $props.scheduleInfo = $sched
                    if ($ticketInfo) { $props.ticketInfo = $ticketInfo }
                }
                $uri = "$script:Arm$($c.Scope)/providers/Microsoft.Authorization/roleAssignmentScheduleRequests/$([guid]::NewGuid())?api-version=$script:Api"
                $res = Invoke-Arm PUT $uri @{ properties = $props }
                $status = $res.properties.status
            }
            'Entra' {
                $body = @{
                    action           = if ($Action -eq 'Activate') { 'selfActivate' } else { 'selfDeactivate' }
                    principalId      = (Get-MeId)
                    roleDefinitionId = $c.RoleDefinitionId
                    directoryScopeId = $c.DirectoryScopeId
                }
                if ($Action -eq 'Activate') {
                    $body.justification = $Justification
                    $body.scheduleInfo  = $sched
                    if ($ticketInfo) { $body.ticketInfo = $ticketInfo }
                }
                $res = Invoke-MgGraphRequest -Method POST -Uri "$script:Graph/roleManagement/directory/roleAssignmentScheduleRequests" `
                    -Body ($body | ConvertTo-Json -Depth 10) -ContentType 'application/json' -OutputType PSObject
                $status = $res.status
            }
            'Group' {
                $body = @{
                    action      = if ($Action -eq 'Activate') { 'selfActivate' } else { 'selfDeactivate' }
                    principalId = (Get-MeId)
                    groupId     = $c.GroupId
                    accessId    = $c.AccessId
                }
                if ($Action -eq 'Activate') {
                    $body.justification = $Justification
                    $body.scheduleInfo  = $sched
                    if ($ticketInfo) { $body.ticketInfo = $ticketInfo }
                }
                $res = Invoke-MgGraphRequest -Method POST -Uri "$script:Graph/identityGovernance/privilegedAccess/group/assignmentScheduleRequests" `
                    -Body ($body | ConvertTo-Json -Depth 10) -ContentType 'application/json' -OutputType PSObject
                $status = $res.status
            }
        }
        $color = if ($status -match 'Pending') { 'Yellow' } else { 'Green' }
        Write-Host ("  {0,-10} {1} @ {2}  [{3}]" -f $Action, $Row.Role, $Row.Scope, $status) -ForegroundColor $color
        Write-PimLog $Action $Row $iso $Justification $status
        $true
    } catch {
        $msg = Get-ErrorText $_
        $script:LastError = ($msg -split "`n")[0]
        if ($Action -eq 'Activate' -and $msg -match 'ExpirationRule|exceed.*duration' -and $Duration -gt [timespan]::FromHours(1)) {
            # The policy max is unknown (often unreadable for non-admins) and shorter than what we asked for
            Write-Host "  note       $($Row.Role) @ $($Row.Scope): $iso is over the policy max, retrying with PT1H" -ForegroundColor DarkYellow
            return (Invoke-PimRequest -Row $Row -Action Activate -Duration ([timespan]::FromHours(1)) -Justification $Justification -Ticket $Ticket)
        }
        if ($Action -eq 'Activate' -and $msg -match 'Ticket' -and -not $Ticket -and -not $script:NoPrompt) {
            $t = Read-Host "  $($Row.Role) @ $($Row.Scope) needs a ticket number (Enter to skip)"
            if ($t) { return (Invoke-PimRequest -Row $Row -Action Activate -Duration $Duration -Justification $Justification -Ticket $t) }
        }
        Write-Host ("  {0,-10} FAILED {1} @ {2}`n    {3}" -f $Action, $Row.Role, $Row.Scope, $msg) -ForegroundColor Red
        Write-PimLog $Action $Row $iso $Justification "FAILED: $(($msg -split "`n")[0])"
        $false
    }
}

function Resolve-ActivationPlan {
    # Works out duration, justification and ticket for one row, using the role's policy where it can be read
    param($Row, [string]$Duration, [string]$Justification, [string]$Ticket, [hashtable]$Cfg)
    $policy = Get-PimPolicy $Row
    $want   = if ($Duration) { $Duration } else { $Cfg.DefaultDuration }
    $ts     = Resolve-Duration $want
    $note   = ''
    if ($null -eq $ts) {                                    # 'max'
        $ts = if ($policy -and $policy.MaxDuration) { $policy.MaxDuration } else { Resolve-Duration $Cfg.DefaultDuration }
        if (-not $ts -or $ts -le [timespan]::Zero) { $ts = [timespan]::FromHours(1) }
        if (-not $policy) { $note = "policy unreadable, so 'max' means $(ConvertTo-IsoDuration $ts)" }
    } elseif ($policy -and $policy.MaxDuration -and $ts -gt $policy.MaxDuration) {
        $note = "clamped $want → $(ConvertTo-IsoDuration $policy.MaxDuration) (policy max)"
        $ts = $policy.MaxDuration
    }
    $missingTicket = $false
    if ($policy -and $policy.RequiresTicket -and -not $Ticket) {
        if ($script:NoPrompt) { $missingTicket = $true }
        else { $Ticket = Read-Host "  Ticket number required for $($Row.Role) @ $($Row.Scope)" }
    }
    if ($policy -and $policy.RequiresApproval) { $note = ($note + ' needs approval: will be Pending').Trim() }
    if ($policy -and $policy.RequiresMfa)      { $note = ($note + ' MFA on activation').Trim() }
    if (-not $policy -and -not $note) { $note = 'policy unknown (no read access), so limits apply server-side' }
    @{ Duration = $ts; Justification = $Justification; Ticket = $Ticket; Note = $note
       PolicyKnown = [bool]$policy; RequiresApproval = [bool]($policy -and $policy.RequiresApproval); MissingTicket = $missingTicket }
}

#endregion

#region display ---------------------------------------------------------------

function Save-PimCache($rows) {
    $cfg = Get-PimConfig
    if (-not $cfg.Cache) { return }
    @{
        Updated = (Get-Date).ToUniversalTime().ToString('o')
        Active  = @($rows | Where-Object Active | ForEach-Object {
            @{ Surface = $_.Surface; Role = $_.Role; Scope = $_.Scope; End = $(if ($_.End) { $_.End.ToUniversalTime().ToString('o') }) }
        })
    } | ConvertTo-Json -Depth 5 | Set-Content -Path $script:CachePath -Encoding utf8
    Protect-File $script:CachePath
}

function Show-PimTable($rows, [int]$WarnMinutes, [switch]$All) {
    # Active roles by default; -All also lists eligible ones. Columns size to their content so SCOPE stays visible
    $now   = Get-Date
    $inv   = [cultureinfo]::InvariantCulture
    $shown = if ($All) { @($rows) } else { @($rows | Where-Object Active) }
    $nAct  = @($rows | Where-Object Active).Count
    $nElig = @($rows | Where-Object { -not $_.Active }).Count
    if (-not $shown) {
        Write-Host '  No active roles.' -ForegroundColor DarkGray
    } else {
        $multi = @($rows | Select-Object -ExpandProperty Surface -Unique).Count -gt 1
        $roleW = [math]::Min(32, [math]::Max(4, ($shown | ForEach-Object { $_.Role.Length } | Measure-Object -Maximum).Maximum))
        $hdr = '{0,-3} ' -f '#'
        if ($multi) { $hdr += '{0,-6}' -f 'SURF' }
        $hdr += ('{0,-7}{1,5}  {2,-9}  {3,-' + $roleW + '}  {4}') -f 'STATE', 'LEFT', 'ENDS', 'ROLE', 'SCOPE'
        Write-Host $hdr -ForegroundColor DarkGray
        for ($i = 0; $i -lt $shown.Count; $i++) {
            $r = $shown[$i]
            $color = if (-not $r.Active) { 'DarkGray' }
                     elseif ($r.MinutesLeft -lt $WarnMinutes) { 'Red' }
                     elseif ($r.MinutesLeft -lt 4 * $WarnMinutes) { 'Yellow' }
                     else { 'Green' }
            $ends = if ($r.End) {
                        if ($r.End.Date -eq $now.Date) { $r.End.ToString('HH:mm', $inv) }
                        elseif ($r.End.Date -eq $now.Date.AddDays(1)) { 'tmrw ' + $r.End.ToString('HH:mm', $inv) }
                        else { $r.End.ToString('ddd HH:mm', $inv) }
                    } else { '' }
            $role  = if ($r.Role.Length -gt $roleW) { $r.Role.Substring(0, $roleW - 1) + '…' } else { $r.Role }
            $state = if ($r.Active) { 'ACTIVE' } else { 'elig' }
            $scope = if ($r.ScopeType -and $r.ScopeType -notin 'subscription', 'tenant') { "$($r.Scope) ($($r.ScopeType))" } else { $r.Scope }
            $line = '{0,-3} ' -f $i
            if ($multi) { $line += '{0,-6}' -f $r.Surface }
            $line += ('{0,-7}{1,5}  {2,-9}  {3,-' + $roleW + '}  {4}') -f $state, $r.Left, $ends, $role, $scope
            Write-Host $line -ForegroundColor $color
        }
    }
    $hint = if ($All) { '' } else { ' (pim -All to list them)' }
    Write-Host ("`n{0} active · {1} eligible{2} · {3}" -f $nAct, $nElig, $hint, $now.ToString('HH:mm:ss', $inv)) -ForegroundColor DarkGray
}

function Select-PimRows($rows, [string]$Title) {
    if (-not $rows -or $rows.Count -eq 0) { Write-Host '  Nothing to pick.' -ForegroundColor DarkGray; return }
    $view = for ($i = 0; $i -lt $rows.Count; $i++) {
        $r = $rows[$i]
        [pscustomobject]@{ '#' = $i; Surface = $r.Surface; State = $(if ($r.Active) { 'ACTIVE' } else { 'elig' }); Left = $r.Left; Role = $r.Role; Scope = $r.Scope }
    }
    $picked =
        if (Get-Command Out-ConsoleGridView -ErrorAction SilentlyContinue) { $view | Out-ConsoleGridView -Title $Title }
        elseif ($IsWindows -and (Get-Command Out-GridView -ErrorAction SilentlyContinue)) { $view | Out-GridView -PassThru -Title $Title }
        else {
            $view | Format-Table -AutoSize | Out-Host
            $ans = Read-Host "${Title}: row numbers (e.g. 0,3,5)"
            $ans -split '[,\s]+' | Where-Object { $_ -match '^\d+$' -and [int]$_ -lt $view.Count } | ForEach-Object { $view[[int]$_] }
        }
    foreach ($p in $picked) { $rows[$p.'#'] }
}

function Send-PimNotification([string]$Title, [string]$Text) {
    try {
        if ($IsWindows -and (Get-Command New-BurntToastNotification -ErrorAction SilentlyContinue)) {
            New-BurntToastNotification -Text $Title, $Text
        } elseif ($IsMacOS) {
            $t = $Text -replace '["\\]', ''; $h = $Title -replace '["\\]', ''
            & osascript -e "display notification `"$t`" with title `"$h`" sound name `"Glass`"" 2>$null
        } elseif ($IsLinux -and (Get-Command notify-send -ErrorAction SilentlyContinue)) {
            & notify-send $Title $Text
        } else {
            Write-Host "`a" -NoNewline
        }
    } catch { Write-Verbose "Notification failed: $_" }
}

#endregion

#region public ----------------------------------------------------------------

function Connect-Pim {
    <#
    .SYNOPSIS Connects Az and Microsoft Graph to the same tenant, requesting only the PIM scopes.
              Both sign-ins are scoped to this PowerShell process, so no token cache is written to disk. You sign in again in each new session.
    .PARAMETER ClientId Your own app registration for Graph (recommended for customer tenants) instead of the shared
              "Microsoft Graph Command Line Tools" app. Give it the delegated PIM scopes, set "assignment required" and target it with Conditional Access.
    #>
    param([string]$TenantId, [string]$ClientId, [switch]$SkipGraph, [switch]$Remember)
    # -Remember keeps the sign-in in Az's normal user token cache (DPAPI-encrypted on Windows), so the
    # desktop app and new terminals can refresh without signing in again. Without it, the sign-in lives in this process only
    $scope = if ($Remember) { 'CurrentUser' } else { 'Process' }
    $a = @{ Scope = $scope }; if ($TenantId) { $a.Tenant = $TenantId }
    if ($Remember -and (Get-Command Enable-AzContextAutosave -ErrorAction SilentlyContinue)) { Enable-AzContextAutosave -Scope CurrentUser | Out-Null }
    # Skip the subscription picker in newer Az: PimWatch queries every scope in the tenant, so the default sub doesn't matter
    if (Get-Command Update-AzConfig -ErrorAction SilentlyContinue) {
        try { Update-AzConfig -LoginExperienceV2 Off -Scope $scope -WarningAction SilentlyContinue | Out-Null } catch {}
    }
    Connect-AzAccount @a -WarningAction SilentlyContinue | Out-Null
    if (-not $TenantId) { $TenantId = (Get-AzContext).Tenant.Id }
    if (-not $SkipGraph) {
        if (Get-Command Connect-MgGraph -ErrorAction SilentlyContinue) {
            $g = @{ TenantId = $TenantId; Scopes = $script:GraphScopes; ContextScope = $scope; NoWelcome = $true }
            if ($ClientId) { $g.ClientId = $ClientId }
            Connect-MgGraph @g
        } else {
            Write-Warning 'Microsoft.Graph.Authentication is not installed, so only Azure resource roles will be shown. Install-Module Microsoft.Graph.Authentication'
        }
    }
    $script:PolicyCache = @{}; $script:NoExpand = @{}; $script:GroupNames = @{}; $script:MeId = $null; $script:ArmRootOk = $true
}

function Get-PimStatus {
    <# .SYNOPSIS Returns every eligible role across the configured surfaces, active ones first, soonest expiry first. #>
    [CmdletBinding()]
    param([ValidateSet('ARM', 'Entra', 'Group')][string[]]$Surface, [switch]$ActiveOnly, [Parameter(DontShow)][switch]$NoCache)
    $cfg = Get-PimConfig
    if (-not $Surface) { $Surface = $cfg.Surfaces }
    $rows = [System.Collections.Generic.List[object]]::new()
    $azOk = Test-Az; $gOk = Test-Graph
    foreach ($s in $Surface) {
        if ($s -eq 'ARM' -and -not $azOk) { Write-Warning 'ARM skipped: not connected (Connect-Pim).'; continue }
        if ($s -ne 'ARM' -and -not $gOk) { Write-Verbose "$s skipped: Microsoft Graph not connected."; continue }
        try {
            $got = switch ($s) { 'ARM' { Get-ArmRows } 'Entra' { Get-EntraRows } 'Group' { Get-GroupRows } }
            foreach ($g in @($got)) { if ($g) { $rows.Add($g) } }
        } catch { Write-Warning "$s skipped: $(Get-ErrorText $_)" }
    }
    $seen = @{}
    $rows = @($rows | Where-Object {
        $k = "$($_.Surface)|$($_.Role)|$($_.Scope)|$($_.Ctx.Scope)$($_.Ctx.DirectoryScopeId)$($_.Ctx.GroupId)$($_.Ctx.AccessId)"
        if ($seen.ContainsKey($k)) { $false } else { $seen[$k] = $true; $true } })
    $sorted = @($rows | Sort-Object @{ e = { -not $_.Active } },
                                    @{ e = { if ($null -ne $_.MinutesLeft) { $_.MinutesLeft } else { [int]::MaxValue } } },
                                    Surface, Scope, Role)
    if (-not $NoCache) { Save-PimCache $sorted }   # a partial (single-surface) fetch must not overwrite the prompt cache
    if ($ActiveOnly) { $sorted = @($sorted | Where-Object Active) }
    $sorted
}

function Show-Pim {
    <# .SYNOPSIS Prints the colour-coded table of active roles (-All adds eligible ones). Alias: pim #>
    [CmdletBinding()]
    param([ValidateSet('ARM', 'Entra', 'Group')][string[]]$Surface, [switch]$All)
    $cfg = Get-PimConfig
    $p = @{}; if ($Surface) { $p.Surface = $Surface }
    Show-PimTable @(Get-PimStatus @p) $cfg.WarnMinutes -All:$All
}

function Enable-PimRole {
    <#
    .SYNOPSIS Activates roles. Alias: pima
    .EXAMPLE pima                         # opens a picker
    .EXAMPLE pima deploy-acme             # activates a bundle from config.json
    .EXAMPLE pima -Role Contributor -Scope 'acme-*' -Duration max -Justification 'CHG0042 deploy'
    #>
    [CmdletBinding(DefaultParameterSetName = 'Pick')]
    param(
        [Parameter(ParameterSetName = 'Bundle', Position = 0)][string]$Bundle,
        [Parameter(ParameterSetName = 'Match', Mandatory)][string]$Role,
        [Parameter(ParameterSetName = 'Match')][string]$Scope = '*',
        [string]$Duration,
        [string]$Justification,
        [string]$Ticket,
        [switch]$Force,
        [Parameter(DontShow)][object[]]$Rows
    )
    $cfg  = Get-PimConfig
    $all  = if ($Rows) { $Rows } else { @(Get-PimStatus) }
    $targets = @()   # list of @{ Row; Duration; Justification }
    switch ($PSCmdlet.ParameterSetName) {
        'Bundle' {
            if (-not $cfg.Bundles.ContainsKey($Bundle)) { throw "No bundle '$Bundle'. Known: $($cfg.Bundles.Keys -join ', ')" }
            foreach ($item in $cfg.Bundles[$Bundle]) {
                $sc  = if ($item.Scope) { $item.Scope } else { '*' }
                $hit = @($all | Where-Object { $_.Role -like $item.Role -and $_.Scope -like $sc })
                if (-not $hit) { Write-Warning "Bundle '$Bundle': no eligible role matches '$($item.Role)' @ '$($item.Scope)'" }
                foreach ($h in $hit) { $targets += @{ Row = $h; Duration = $item.Duration; Justification = $item.Justification } }
            }
        }
        'Match' { foreach ($h in @($all | Where-Object { $_.Role -like $Role -and $_.Scope -like $Scope })) { $targets += @{ Row = $h } } }
        'Pick'  { foreach ($h in @(Select-PimRows @($all | Where-Object { -not $_.Active }) 'Activate')) { $targets += @{ Row = $h } } }
    }
    $targets = @($targets | Where-Object { -not $_.Row.Active -or $(Write-Host "  skip       $($_.Row.Role) @ $($_.Row.Scope) is already active ($($_.Row.Left) left). Use pimr to renew it." -ForegroundColor DarkGray; $false) })
    if (-not $targets) { Write-Host '  Nothing to activate.' -ForegroundColor DarkGray; return }

    # Confirm before activating several roles or any directory role, so a broad wildcard can't quietly take Global Admin
    $picked = $PSCmdlet.ParameterSetName -eq 'Pick'
    # (choosing rows in the picker already counts as confirmation)
    if (-not $Force -and -not $picked -and ($targets.Count -gt 1 -or @($targets | Where-Object { $_.Row.Surface -eq 'Entra' }).Count)) {
        Write-Host "  About to activate $($targets.Count) role(s):" -ForegroundColor Cyan
        foreach ($t in $targets) { Write-Host "    $($t.Row.Surface.PadRight(5)) $($t.Row.Role) @ $($t.Row.Scope)" -ForegroundColor Cyan }
        if ((Read-Host '  Continue? [y/N]') -notmatch '^(y|yes)$') { Write-Host '  Cancelled.' -ForegroundColor DarkGray; return }
    }

    $just = $Justification
    $needJust = @($targets | Where-Object { -not $_.Justification }).Count -gt 0
    if ($needJust -and -not $just) { $just = Read-Host '  Justification' }

    foreach ($t in $targets) {
        $r = $t.Row
        $j = if ($Justification) { $Justification } elseif ($t.Justification) { $t.Justification } else { $just }
        $d = if ($Duration) { $Duration } else { $t.Duration }
        $plan = Resolve-ActivationPlan -Row $r -Duration $d -Justification $j -Ticket $Ticket -Cfg $cfg
        if ($plan.Note) { Write-Host "  note       $($r.Role) @ $($r.Scope): $($plan.Note)" -ForegroundColor DarkYellow }
        [void](Invoke-PimRequest -Row $r -Action Activate -Duration $plan.Duration -Justification $plan.Justification -Ticket $plan.Ticket)
    }
}

function Disable-PimRole {
    <#
    .SYNOPSIS Deactivates roles once you're done (good JIT hygiene). Alias: pimd
    .EXAMPLE pimd            # opens a picker over active roles
    .EXAMPLE pimd -All       # deactivates everything, e.g. at the end of the day
    #>
    [CmdletBinding(DefaultParameterSetName = 'Pick')]
    param(
        [Parameter(ParameterSetName = 'All')][switch]$All,
        [Parameter(ParameterSetName = 'Match', Mandatory)][string]$Role,
        [Parameter(ParameterSetName = 'Match')][string]$Scope = '*',
        [Parameter(DontShow)][object[]]$Rows
    )
    $active = @($(if ($Rows) { $Rows } else { Get-PimStatus }) | Where-Object Active)
    $targets = switch ($PSCmdlet.ParameterSetName) {
        'All'   { $active }
        'Match' { $active | Where-Object { $_.Role -like $Role -and $_.Scope -like $Scope } }
        'Pick'  { Select-PimRows $active 'Deactivate' }
    }
    foreach ($r in @($targets)) { [void](Invoke-PimRequest -Row $r -Action Deactivate -Justification 'Done') }
}

function Update-PimRole {
    <#
    .SYNOPSIS Renews active roles by deactivating and reactivating them, since PIM has no in-place extend. Alias: pimr
    .EXAMPLE pimr                 # renews everything that expires within WarnMinutes
    .EXAMPLE pimr -Within 60      # renews everything that expires within the hour
    .EXAMPLE pimr -Pick
    .NOTES Azure refuses deactivation in the first 5 minutes after you activate. You also lose access for a few seconds during the swap.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Within')]
    param(
        [Parameter(ParameterSetName = 'Within')][int]$Within,
        [Parameter(ParameterSetName = 'Pick')][switch]$Pick,
        [string]$Duration,
        [string]$Justification,
        [string]$Ticket,
        [Parameter(DontShow)][object[]]$Rows
    )
    $cfg = Get-PimConfig
    if (-not $PSBoundParameters.ContainsKey('Within')) { $Within = $cfg.WarnMinutes }
    $active = @($(if ($Rows) { $Rows } else { Get-PimStatus }) | Where-Object Active)
    $targets = if ($Pick) { @(Select-PimRows $active 'Renew') } else { @($active | Where-Object { $_.MinutesLeft -lt $Within }) }
    if (-not $targets) { Write-Host "  Nothing expires within $Within min." -ForegroundColor DarkGray; return }
    $just = if ($Justification) { $Justification } else { Read-Host '  Justification for the renewal' }
    foreach ($r in $targets) {
        $plan = Resolve-ActivationPlan -Row $r -Duration $Duration -Justification $just -Ticket $Ticket -Cfg $cfg
        if ($plan.Note) { Write-Host "  note       $($r.Role) @ $($r.Scope): $($plan.Note)" -ForegroundColor DarkYellow }
        # Renewing drops access first. If the role needs approval, or its policy is unknown, you might not get it back
        if ($plan.RequiresApproval -or -not $plan.PolicyKnown) {
            $why = if ($plan.RequiresApproval) { 'needs approval, so access stays off until someone approves' } else { 'has an unreadable policy, so reactivation might fail' }
            if ((Read-Host "  $($r.Role) @ $($r.Scope) $why. Renew anyway? [y/N]") -notmatch '^(y|yes)$') { continue }
        }
        if (-not (Invoke-PimRequest -Row $r -Action Deactivate -Justification 'Renew')) { continue }
        # Deactivation is asynchronous: wait until it's gone, then retry activation with backoff
        $gone = Wait-PimInactive $r -TimeoutSeconds 60
        if (-not $gone) { Write-Host '  note       deactivation still processing, attempting activation anyway' -ForegroundColor DarkYellow }
        $ok = $false
        foreach ($delay in 0, 5, 10, 20, 30) {
            if ($delay) { Start-Sleep -Seconds $delay }
            if (Invoke-PimRequest -Row $r -Action Activate -Duration $plan.Duration -Justification $plan.Justification -Ticket $plan.Ticket) { $ok = $true; break }
        }
        if (-not $ok) {
            Send-PimNotification 'PIM renew FAILED' "$($r.Role) @ $($r.Scope) is now INACTIVE: reactivate it manually"
            Write-Host "  !!         $($r.Role) @ $($r.Scope) is now inactive. Reactivate it with pima or in the portal." -ForegroundColor Red
        }
    }
}

function Wait-PimInactive($Row, [int]$TimeoutSeconds = 60) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        try {
            $still = @(Get-PimStatus -Surface $Row.Surface -ActiveOnly -NoCache | Where-Object { $_.Role -eq $Row.Role -and $_.Scope -eq $Row.Scope })
            if (-not $still) { return $true }
        } catch {}
    }
    $false
}

function Watch-Pim {
    <#
    .SYNOPSIS Live dashboard with desktop alerts before roles expire. Keys: r renew · a activate · d deactivate · q quit. Alias: pimw
    #>
    param([int]$RefreshSeconds = 60)
    $cfg = Get-PimConfig
    $notified = @{}
    $showAll  = $false
    while ($true) {
        $rows = @(Get-PimStatus)
        Clear-Host
        Show-PimTable $rows $cfg.WarnMinutes -All:$showAll
        Write-Host "[r] renew expiring   [a] activate   [d] deactivate   [e] show/hide eligible   [q] quit   (refreshes every $RefreshSeconds s)" -ForegroundColor DarkGray
        foreach ($r in @($rows | Where-Object { $_.Active -and $_.MinutesLeft -lt $cfg.WarnMinutes })) {
            $k = "$($r.Surface)|$($r.Role)|$($r.Scope)|$($r.End)"
            if (-not $notified.ContainsKey($k)) {
                Send-PimNotification 'PIM role expiring' "$($r.Role) @ $($r.Scope) ends $($r.End.ToString('HH:mm'))"
                $notified[$k] = $true
            }
        }
        $deadline = (Get-Date).AddSeconds($RefreshSeconds)
        $key = $null
        while (-not $key -and (Get-Date) -lt $deadline) {
            if ([Console]::KeyAvailable) { $key = "$([Console]::ReadKey($true).KeyChar)".ToLowerInvariant() }
            else { Start-Sleep -Milliseconds 250 }
        }
        switch ($key) {
            'q' { return }
            'e' { $showAll = -not $showAll }
            'r' { Update-PimRole -Rows $rows }
            'a' { Enable-PimRole -Rows $rows }
            'd' { Disable-PimRole -Rows $rows }
        }
        if ($key -in 'r', 'a', 'd') { Read-Host '  Enter to continue' | Out-Null }
    }
}

function Get-PimPrompt {
    <#
    .SYNOPSIS Prompt segment, e.g. "PIM 3 ▲0:42". It reads only the local cache, so it's instant.
              Shows the count of active roles and the time left on the one expiring soonest. A trailing ? means the cache is over 30 min old.
    #>
    param([switch]$NoColor)
    if (-not (Test-Path $script:CachePath)) { return '' }
    try { $c = Get-Content $script:CachePath -Raw | ConvertFrom-Json } catch { return '' }
    $now  = Get-Date
    $ends = @($c.Active | ForEach-Object { ConvertTo-Local $_.End } | Where-Object { $_ -gt $now } | Sort-Object)
    if (-not $ends) { return '' }
    $min   = [int][math]::Floor(($ends[0] - $now).TotalMinutes)
    $stale = if (((Get-Date) - (ConvertTo-Local $c.Updated)).TotalMinutes -gt 30) { '?' } else { '' }
    $txt   = "PIM $($ends.Count) ▲$(Format-Left $min)$stale"
    if ($NoColor) { return $txt }
    $warn  = (Get-PimConfig).WarnMinutes
    $code  = if ($min -lt $warn) { 31 } elseif ($min -lt 4 * $warn) { 33 } else { 32 }
    "$([char]27)[${code}m$txt$([char]27)[0m"
}

function Get-PimLog {
    <# .SYNOPSIS Activation history, for audit and time reporting. #>
    param([datetime]$Since = (Get-Date).Date.AddDays(-7))
    if (-not (Test-Path $script:LogPath)) { return }
    Import-Csv $script:LogPath | Where-Object { [datetime]::Parse($_.Timestamp, [cultureinfo]::InvariantCulture) -ge $Since }
}

#region desktop app ------------------------------------------------------------
# Used by the PIM tray app. No prompts, and output is one line starting with ##PIMJSON##

function Get-PimRowKey($r) {
    "$($r.Surface)|$($r.Ctx.Scope)$($r.Ctx.DirectoryScopeId)$($r.Ctx.GroupId)|$(($r.Ctx.RoleDefinitionId -split '/')[-1])$($r.Ctx.AccessId)"
}

function Write-PimJson($obj) { '##PIMJSON##' + ($obj | ConvertTo-Json -Depth 6 -Compress) }

function Get-PimAppStatus {
    $ctx = Get-AzContext -ErrorAction SilentlyContinue
    if (-not $ctx) { return Write-PimJson @{ ok = $false; error = 'signin'; message = 'Not signed in.' } }
    $w = @()
    $rows = @(Get-PimStatus -WarningVariable w -WarningAction SilentlyContinue)
    $warn = @($w | ForEach-Object { "$_" })
    $needSignin = [bool]($warn | Where-Object { $_ -match 'ARM skipped' -and $_ -match 'token|login|sign|AADSTS|interaction|Connect-' })
    Write-PimJson @{
        version  = "$($MyInvocation.MyCommand.Module.Version)"
        ok       = -not $needSignin
        error    = if ($needSignin) { 'signin' } else { $null }
        message  = if ($needSignin) { $warn[0] } else { $null }
        at       = (Get-Date).ToUniversalTime().ToString('o')
        tenant   = "$($ctx.Tenant.Id)"
        account  = "$($ctx.Account.Id)"
        warn     = (Get-PimConfig).WarnMinutes
        warnings = $warn
        rows     = @($rows | ForEach-Object {
            @{ key = Get-PimRowKey $_; surface = $_.Surface; role = $_.Role; scope = $_.Scope; scopeType = $_.ScopeType
               active = $_.Active; end = $(if ($_.End) { $_.End.ToUniversalTime().ToString('o') }) }
        })
    }
}

function Invoke-PimAppAction {
    param([ValidateSet('Activate', 'Deactivate', 'Renew')][string]$Action, [string[]]$Key, [string]$Duration,
          [string]$Justification, [string]$Ticket)
    $script:NoPrompt = $true
    try {
        $cfg  = Get-PimConfig
        $rows = @(Get-PimStatus -NoCache)
        $results = foreach ($k in $Key) {
            $r = $rows | Where-Object { (Get-PimRowKey $_) -eq $k } | Select-Object -First 1
            $name = if ($r) { "$($r.Role) @ $($r.Scope)" } else { $k }
            $script:LastError = $null
            if (-not $r) { @{ key = $k; name = $name; ok = $false; message = 'Role no longer found. Refresh and try again.' }; continue }
            if ($Action -ne 'Deactivate' -and -not $Justification) { @{ key = $k; name = $name; ok = $false; message = 'A justification is required.' }; continue }
            switch ($Action) {
                'Deactivate' {
                    if (-not $r.Active) { @{ key = $k; name = $name; ok = $true; message = 'Already inactive.' }; break }
                    $ok = Invoke-PimRequest -Row $r -Action Deactivate -Justification 'Done' 6>$null
                    @{ key = $k; name = $name; ok = $ok; message = $(if ($ok) { 'Deactivated.' } else { $script:LastError }) }
                }
                default {
                    $plan = Resolve-ActivationPlan -Row $r -Duration $Duration -Justification $Justification -Ticket $Ticket -Cfg $cfg
                    if ($plan.MissingTicket) { @{ key = $k; name = $name; ok = $false; message = 'This role requires a ticket number.' }; break }
                    if ($Action -eq 'Activate' -and $r.Active) { @{ key = $k; name = $name; ok = $true; message = 'Already active.' }; break }
                    if ($Action -eq 'Renew') {
                        if (-not $r.Active) { @{ key = $k; name = $name; ok = $false; message = 'Not active. Activate it instead.' }; break }
                        if ($plan.RequiresApproval) { @{ key = $k; name = $name; ok = $false; message = "Needs approval, so it can't be kept active from here. Activate it again in the portal." }; break }
                        if (-not (Invoke-PimRequest -Row $r -Action Deactivate -Justification 'Renew' 6>$null)) {
                            @{ key = $k; name = $name; ok = $false; message = "Couldn't deactivate it (Azure refuses within 5 min of activation): $script:LastError" }; break
                        }
                        [void](Wait-PimInactive $r -TimeoutSeconds 60)
                    }
                    $ok = $false
                    foreach ($delay in $(if ($Action -eq 'Renew') { 0, 5, 10, 20, 30 } else { 0 })) {
                        if ($delay) { Start-Sleep -Seconds $delay }
                        if (Invoke-PimRequest -Row $r -Action Activate -Duration $plan.Duration -Justification $plan.Justification -Ticket $plan.Ticket 6>$null) { $ok = $true; break }
                    }
                    $msg = if ($ok) { "Active for $(ConvertTo-IsoDuration $plan.Duration)." + $(if ($plan.Note) { " $($plan.Note)" } else { '' }) }
                           elseif ($Action -eq 'Renew') { "Couldn't keep it active. The role is now inactive. $script:LastError" }
                           else { $script:LastError }
                    @{ key = $k; name = $name; ok = $ok; message = $msg }
                }
            }
        }
        [void](Get-PimStatus)   # refresh the prompt cache after changes
        Write-PimJson @{ ok = $true; results = @($results) }
    } finally { $script:NoPrompt = $false }
}

#endregion

function Start-PimWatchTray {
    <#
    .SYNOPSIS Starts PIM Watch for Windows, the standalone tray app, in the background.
    .PARAMETER Minimized Starts in the tray only, without opening the window.
    #>
    param([switch]$Minimized)
    if (-not $IsWindows) { throw 'The PIM Watch tray app runs on Windows only.' }
    $tray = Join-Path $PSScriptRoot 'PimWatch-Tray.ps1'
    $pw   = (Get-Process -Id $PID).Path
    $a    = "-NoProfile -STA -WindowStyle Hidden -File `"$tray`"" + $(if ($Minimized) { ' -Minimized' } else { '' })
    Start-Process $pw -ArgumentList $a -WindowStyle Hidden
}

Set-Alias pim  Show-Pim
Set-Alias pimw Watch-Pim
Set-Alias pima Enable-PimRole
Set-Alias pimd Disable-PimRole
Set-Alias pimr Update-PimRole

Export-ModuleMember -Function Connect-Pim, Get-PimStatus, Show-Pim, Watch-Pim, Enable-PimRole, Disable-PimRole, Update-PimRole, Get-PimPrompt, Get-PimLog, Get-PimAppStatus, Invoke-PimAppAction, Start-PimWatchTray `
                    -Alias pim, pimw, pima, pimd, pimr
#endregion
