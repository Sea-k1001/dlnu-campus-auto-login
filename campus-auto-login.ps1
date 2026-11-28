[CmdletBinding()]
param(
    [ValidateSet('Run', 'Install', 'Uninstall', 'Check')]
    [string]$Mode = 'Run'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$configPath = Join-Path $PSScriptRoot 'campus.config.json'
$connectivityUri = [uri]'http://www.msftconnecttest.com/connecttest.txt'

function Read-CampusConfig {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw 'Missing campus.config.json. Copy campus.config.example.json and fill it locally.'
    }
    try {
        $config = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        throw 'campus.config.json is not valid JSON.'
    }
    foreach ($name in 'gateway', 'accessController', 'username', 'password') {
        $prop = if ($null -ne $config) { $config.PSObject.Properties[$name] }
        if ($null -eq $prop -or $prop.Value -isnot [string]) {
            throw "Config field '$name' must be a JSON string."
        }
        if ($name -ne 'accessController' -and [string]::IsNullOrWhiteSpace($prop.Value)) {
            throw "Config field '$name' must not be empty."
        }
    }

    $gateway = $null
    if ($config.gateway -notmatch '^https?://[^/?#]+/?$' -or
        -not [uri]::TryCreate($config.gateway, [UriKind]::Absolute, [ref]$gateway) -or
        $gateway.UserInfo -or -not $gateway.Host -or $gateway.AbsolutePath -ne '/') {
        throw 'gateway must be the official portal origin, for example https://portal.example.com.'
    }

    [pscustomobject]@{
        Gateway = $gateway
        AccessController = $config.accessController
        Username = $config.username
        Password = $config.password
    }
}

function ConvertTo-FormBody {
    param([System.Collections.IDictionary]$Fields)
    $pairs = foreach ($key in $Fields.Keys) {
        '{0}={1}' -f [Net.WebUtility]::UrlEncode([string]$key),
            [Net.WebUtility]::UrlEncode([string]$Fields[$key])
    }
    return ($pairs -join '&')
}

function Invoke-PortalRequest {
    param([uri]$Uri, [string]$Form)
    $request = [Net.HttpWebRequest][Net.WebRequest]::Create($Uri)
    $request.Proxy = $null
    $request.AllowAutoRedirect = $false
    $request.Timeout = 5000
    $request.ReadWriteTimeout = 5000
    $response = $null
    try {
        if ($PSBoundParameters.ContainsKey('Form')) {
            $request.Method = 'POST'
            $request.ContentType = 'application/x-www-form-urlencoded'
            $bytes = [Text.Encoding]::UTF8.GetBytes($Form)
            $request.ContentLength = $bytes.Length
            $writer = $request.GetRequestStream()
            try { $writer.Write($bytes, 0, $bytes.Length) } finally { $writer.Dispose() }
        }
        try {
            $response = [Net.HttpWebResponse]$request.GetResponse()
        } catch [Net.WebException] {
            if ($null -eq $_.Exception.Response) {
                return [pscustomobject]@{ Status = 0; Location = $null; Text = '' }
            }
            $response = [Net.HttpWebResponse]$_.Exception.Response
        }
        $body = ''
        if ([int]$response.StatusCode -eq 200) {
            $reader = [IO.StreamReader]::new($response.GetResponseStream(), [Text.Encoding]::UTF8)
            try {
                $buffer = New-Object 'char[]' 16384
                $length = $reader.ReadBlock($buffer, 0, $buffer.Length)
                $body = [string]::new($buffer, 0, $length)
            } finally { $reader.Dispose() }
        }
        return [pscustomobject]@{
            Status = [int]$response.StatusCode
            Location = $response.Headers['Location']
            Text = $body
        }
    } catch [Net.WebException], [IO.IOException] {
        return [pscustomobject]@{ Status = 0; Location = $null; Text = '' }
    } finally {
        if ($null -ne $response) { $response.Dispose() }
    }
}

function Test-Online {
    param($Response)
    return ($Response.Status -eq 200 -and $Response.Text.Trim() -ceq 'Microsoft Connect Test')
}

function Get-PortalQuery {
    param($Response, [uri]$BaseUri, [uri]$Gateway)
    $target = $null
    if ($Response.Status -ge 300 -and $Response.Status -lt 400 -and
        $Response.Location -and [uri]::TryCreate($BaseUri, $Response.Location, [ref]$target) -and
        $target.GetLeftPart([UriPartial]::Authority) -eq $Gateway.GetLeftPart([UriPartial]::Authority) -and
        $target.AbsolutePath -match '(?i)/index\.jsp$' -and $target.Query.Length -gt 1) {
        return $target.Query.Substring(1)
    }
    return ''
}

function Start-CampusLogin {
    param($Config)
    $endpoint = [uri]::new($Config.Gateway, '/eportal/InterFace.do?method=login')
    $site = $null
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        $probe = Invoke-PortalRequest -Uri $connectivityUri
        if (Test-Online $probe) {
            Write-Host 'Internet is already available.'
            return
        }

        $site = Invoke-PortalRequest -Uri $Config.Gateway
        if ($site.Status -gt 0) { break }
        if ($attempt -lt 6) { Start-Sleep -Seconds 5 }
    }
    if ($site.Status -eq 0) {
        throw 'The campus gateway is unreachable. Connect to campus Wi-Fi or Ethernet and verify the gateway.'
    }

    $portalQuery = Get-PortalQuery $probe $connectivityUri $Config.Gateway
    if (-not $portalQuery) { $portalQuery = Get-PortalQuery $site $Config.Gateway $Config.Gateway }
    if (-not $portalQuery -and $Config.AccessController) {
        $portalQuery = ConvertTo-FormBody ([ordered]@{ wlanacname = $Config.AccessController })
    }
    if (-not $portalQuery) {
        throw 'No matching portal redirect was found. Verify the gateway or set accessController.'
    }

    $reply = Invoke-PortalRequest -Uri $endpoint -Form (ConvertTo-FormBody ([ordered]@{
        userId = $Config.Username
        password = $Config.Password
        queryString = $portalQuery
    }))
    try {
        if ($reply.Status -ne 200) { throw 'Unexpected HTTP status' }
        $status = ($reply.Text | ConvertFrom-Json).result
    } catch {
        throw 'The portal did not return a valid login result. Check the official portal in your browser.'
    }
    if ($status -cne 'success') {
        throw 'The portal did not accept the login. Verify your credentials in the official browser portal.'
    }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        if (Test-Online (Invoke-PortalRequest -Uri $connectivityUri)) {
            Write-Host 'Campus login succeeded and Internet access was verified.'
            return
        }
        if ($attempt -lt 3) { Start-Sleep -Seconds 2 }
    }
    throw 'The portal accepted the login, but Internet access could not be verified.'
}

try {
    switch ($Mode) {
        'Check' {
            $null = Read-CampusConfig -Path $configPath
            Write-Host 'Configuration is valid. No network request was made.'
        }
        'Run' {
            Start-CampusLogin -Config (Read-CampusConfig -Path $configPath)
        }
        'Install' {
            $null = Read-CampusConfig -Path $configPath
            $shortcutPath = Join-Path ([Environment]::GetFolderPath('Startup')) 'DLNUCampusAutoLogin.lnk'
            $shell = New-Object -ComObject WScript.Shell
            $shortcut = $shell.CreateShortcut($shortcutPath)
            $shortcut.TargetPath = Join-Path $PSHOME 'powershell.exe'
            $shortcut.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
            $shortcut.WorkingDirectory = $PSScriptRoot
            $shortcut.WindowStyle = 7
            $shortcut.Save()
            Write-Host 'Installed for the current Windows user.'
        }
        'Uninstall' {
            $shortcutPath = Join-Path ([Environment]::GetFolderPath('Startup')) 'DLNUCampusAutoLogin.lnk'
            if (Test-Path -LiteralPath $shortcutPath) { Remove-Item -LiteralPath $shortcutPath }
            Write-Host 'Startup shortcut is not installed.'
        }
    }
    exit 0
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
