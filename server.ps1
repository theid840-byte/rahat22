param(
  [int]$Port = 8080,
  [string]$Root = $PSScriptRoot
)

if ([string]::IsNullOrWhiteSpace($Root)) {
  $Root = (Get-Location).Path
}

try {
  [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
} catch {}

$uploadDir = Join-Path $Root "assets\media\uploads"
if (-not (Test-Path $uploadDir)) {
  New-Item -ItemType Directory -Path $uploadDir -Force | Out-Null
}

$shared = [hashtable]::Synchronized(@{
  Root       = $Root
  UploadDir  = $uploadDir
  FileLock   = New-Object object
  MimeTypes  = @{
    ".html"  = "text/html; charset=utf-8"
    ".css"   = "text/css; charset=utf-8"
    ".js"    = "application/javascript; charset=utf-8"
    ".json"  = "application/json; charset=utf-8"
    ".png"   = "image/png"
    ".jpg"   = "image/jpeg"
    ".jpeg"  = "image/jpeg"
    ".webp"  = "image/webp"
    ".gif"   = "image/gif"
    ".svg"   = "image/svg+xml"
    ".otf"   = "font/otf"
    ".ttf"   = "font/ttf"
    ".woff"  = "font/woff"
    ".woff2" = "font/woff2"
    ".ico"   = "image/x-icon"
  }
})

$workerScript = {
  param($client, $shared)

  function Send-HttpResponse($stream, [int]$statusCode, [string]$contentType, [byte[]]$bodyBytes, [string]$method = "GET") {
    $reason = switch ($statusCode) {
      200 { "OK" }
      204 { "No Content" }
      400 { "Bad Request" }
      401 { "Unauthorized" }
      403 { "Forbidden" }
      404 { "Not Found" }
      500 { "Internal Server Error" }
      default { "OK" }
    }
    $len = if ($bodyBytes) { $bodyBytes.Length } else { 0 }
    $hdr = "HTTP/1.1 $statusCode $reason`r`n" +
           "Content-Type: $contentType`r`n" +
           "Content-Length: $len`r`n" +
           "Connection: close`r`n" +
           "Access-Control-Allow-Origin: *`r`n" +
           "Access-Control-Allow-Methods: GET, POST, OPTIONS`r`n" +
           "Access-Control-Allow-Headers: Content-Type`r`n" +
           "Cache-Control: no-store, no-cache, must-revalidate, max-age=0`r`n" +
           "Pragma: no-cache`r`n" +
           "Expires: 0`r`n`r`n"
    $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes($hdr)
    $stream.Write($hdrBytes, 0, $hdrBytes.Length)
    if ($method -ne "HEAD" -and $statusCode -ne 204 -and $len -gt 0) {
      $stream.Write($bodyBytes, 0, $len)
    }
    $stream.Flush()
  }

  function Send-Json($stream, [int]$statusCode, $obj) {
    $json = if ($obj -is [string]) { $obj } else { $obj | ConvertTo-Json -Depth 20 -Compress }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    Send-HttpResponse $stream $statusCode "application/json; charset=utf-8" $bytes "GET"
  }

  function Read-HttpRequest($stream) {
    $headerMem = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 8192
    $headerEndIdx = -1
    $extraBytes = $null

    while ($true) {
      $read = $stream.Read($buf, 0, $buf.Length)
      if ($read -le 0) { break }
      $headerMem.Write($buf, 0, $read)
      $all = $headerMem.ToArray()
      $startCheck = [Math]::Max(0, $all.Length - $read - 3)
      for ($i = $startCheck; $i -le $all.Length - 4; $i++) {
        if ($all[$i] -eq 13 -and $all[$i + 1] -eq 10 -and $all[$i + 2] -eq 13 -and $all[$i + 3] -eq 10) {
          $headerEndIdx = $i
          break
        }
      }
      if ($headerEndIdx -ge 0) {
        $afterOffset = $headerEndIdx + 4
        $extraLen = $all.Length - $afterOffset
        if ($extraLen -gt 0) {
          $extraBytes = New-Object byte[] $extraLen
          [Array]::Copy($all, $afterOffset, $extraBytes, 0, $extraLen)
        } else {
          $extraBytes = New-Object byte[] 0
        }
        break
      }
      if ($headerMem.Length -gt 65536) { break }
    }

    if ($headerEndIdx -lt 0) { return $null }

    $rawHeaders = [System.Text.Encoding]::ASCII.GetString($headerMem.ToArray(), 0, $headerEndIdx)
    $lines = $rawHeaders -split "`r`n"
    if ($lines.Count -eq 0) { return $null }

    $reqLineParts = $lines[0].Split(' ')
    if ($reqLineParts.Count -lt 2) { return $null }

    $method = $reqLineParts[0].ToUpperInvariant()
    $rawTarget = $reqLineParts[1]
    $qIdx = $rawTarget.IndexOf('?')
    $urlPath = if ($qIdx -ge 0) { $rawTarget.Substring(0, $qIdx) } else { $rawTarget }

    $headers = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
      $colon = $lines[$i].IndexOf(':')
      if ($colon -gt 0) {
        $k = $lines[$i].Substring(0, $colon).Trim().ToLowerInvariant()
        $v = $lines[$i].Substring($colon + 1).Trim()
        $headers[$k] = $v
      }
    }

    $contentLen = 0
    if ($headers.ContainsKey("content-length")) {
      [void][int]::TryParse($headers["content-length"], [ref]$contentLen)
    }

    $bodyText = ""
    if ($contentLen -gt 0) {
      $bodyMem = New-Object System.IO.MemoryStream
      if ($extraBytes -and $extraBytes.Length -gt 0) {
        $take = [Math]::Min($extraBytes.Length, $contentLen)
        $bodyMem.Write($extraBytes, 0, $take)
      }
      while ($bodyMem.Length -lt $contentLen) {
        $need = [Math]::Min($buf.Length, $contentLen - [int]$bodyMem.Length)
        $r = $stream.Read($buf, 0, $need)
        if ($r -le 0) { break }
        $bodyMem.Write($buf, 0, $r)
      }
      $bodyText = [System.Text.Encoding]::UTF8.GetString($bodyMem.ToArray())
    }

    return @{
      Method  = $method
      UrlPath = $urlPath
      Headers = $headers
      Body    = $bodyText
    }
  }

  $Root = $shared.Root
  $uploadDir = $shared.UploadDir
  $mimeTypes = $shared.MimeTypes
  $fileLock = $shared.FileLock
  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

  $client.ReceiveTimeout = 10000
  $client.SendTimeout = 15000
  $stream = $client.GetStream()

  try {
    $req = Read-HttpRequest $stream
    if (-not $req) { return }

    $method = $req.Method
    $urlPath = $req.UrlPath
    $body = $req.Body

    if ($method -eq "OPTIONS") {
      Send-HttpResponse $stream 204 "text/plain" ([byte[]]@()) $method
      return
    }

    $adminFile = Join-Path $Root "data\admin.json"
    [System.Threading.Monitor]::Enter($fileLock)
    try {
      if (-not (Test-Path $adminFile)) {
        $defaultAdmin = @{ adminId = "1"; password = "1" } | ConvertTo-Json
        [System.IO.File]::WriteAllText($adminFile, $defaultAdmin, $utf8NoBom)
      }
    } finally {
      [System.Threading.Monitor]::Exit($fileLock)
    }

    if ($urlPath -eq "/api/admin-login" -and $method -eq "POST") {
      try {
        $creds = $body | ConvertFrom-Json
        $stored = [System.IO.File]::ReadAllText($adminFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $inId = ([string]$creds.id).Trim()
        $inPw = [string]$creds.password
        $storedId = ([string]$stored.adminId).Trim()
        if ($inId.ToLowerInvariant() -ceq $storedId.ToLowerInvariant() -and $inPw -ceq [string]$stored.password) {
          Send-Json $stream 200 @{ success = $true; adminId = $stored.adminId }
        } else {
          Send-Json $stream 401 @{ success = $false; error = "Invalid Admin ID or Password" }
        }
      } catch {
        Send-Json $stream 400 @{ success = $false; error = $_.Exception.Message }
      }
      return
    }

    if ($urlPath -eq "/api/admin-update" -and $method -eq "POST") {
      try {
        $payload = $body | ConvertFrom-Json
        [System.Threading.Monitor]::Enter($fileLock)
        try {
          $stored = [System.IO.File]::ReadAllText($adminFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
          if ([string]$payload.currentPassword -cne [string]$stored.password) {
            Send-Json $stream 401 @{ success = $false; error = "Current password is incorrect" }
            return
          }
          $nextId = if ([string]::IsNullOrWhiteSpace([string]$payload.newId)) { [string]$stored.adminId } else { ([string]$payload.newId).Trim() }
          $nextPw = if ([string]::IsNullOrWhiteSpace([string]$payload.newPassword)) { [string]$stored.password } else { [string]$payload.newPassword }
          $updated = @{ adminId = $nextId; password = $nextPw } | ConvertTo-Json
          [System.IO.File]::WriteAllText($adminFile, $updated, $utf8NoBom)
        } finally {
          [System.Threading.Monitor]::Exit($fileLock)
        }
        Send-Json $stream 200 @{ success = $true; adminId = $nextId; message = "Admin credentials updated" }
      } catch {
        Send-Json $stream 500 @{ success = $false; error = $_.Exception.Message }
      }
      return
    }

    $saveRoutes = @{
      "/api/save-home"     = "data\home.json"
      "/api/save-catalog"  = "data\catalog.json"
      "/api/save-menus"    = "data\menus.json"
      "/api/save-settings" = "data\settings.json"
    }
    if ($saveRoutes.ContainsKey($urlPath) -and $method -eq "POST") {
      try {
        $null = ($body | ConvertFrom-Json)
        $dest = Join-Path $Root $saveRoutes[$urlPath]
        [System.Threading.Monitor]::Enter($fileLock)
        try {
          [System.IO.File]::WriteAllText($dest, $body, $utf8NoBom)
        } finally {
          [System.Threading.Monitor]::Exit($fileLock)
        }
        Send-Json $stream 200 @{ success = $true; message = "Saved successfully" }
      } catch {
        Send-Json $stream 500 @{ success = $false; error = $_.Exception.Message }
      }
      return
    }

    $getRoutes = @{
      "/api/get-catalog"  = @{ File = "data\catalog.json";  Default = '{"sections":[],"categoryMap":{},"products":[]}' }
      "/api/get-home"     = @{ File = "data\home.json";     Default = '{"widgets":[]}' }
      "/api/get-menus"    = @{ File = "data\menus.json";    Default = '{"mainMenu":[],"footerMenu":[]}' }
      "/api/get-pages"    = @{ File = "data\pages.json";    Default = "{}" }
      "/api/get-settings" = @{ File = "data\settings.json"; Default = "{}" }
      "/api/get-orders"   = @{ File = "data\orders.json";   Default = "[]" }
    }
    if ($getRoutes.ContainsKey($urlPath) -and $method -eq "GET") {
      $cfg = $getRoutes[$urlPath]
      $targetJson = Join-Path $Root $cfg.File
      try {
        if (-not (Test-Path $targetJson)) {
          Send-Json $stream 200 $cfg.Default
        } else {
          $txt = [System.IO.File]::ReadAllText($targetJson, [System.Text.Encoding]::UTF8)
          if ([string]::IsNullOrWhiteSpace($txt)) { $txt = $cfg.Default }
          Send-Json $stream 200 $txt
        }
      } catch {
        Send-Json $stream 500 @{ success = $false; error = $_.Exception.Message }
      }
      return
    }

    $ordersFile = Join-Path $Root "data\orders.json"
    [System.Threading.Monitor]::Enter($fileLock)
    try {
      if (-not (Test-Path $ordersFile)) {
        [System.IO.File]::WriteAllText($ordersFile, "[]", $utf8NoBom)
      }
    } finally {
      [System.Threading.Monitor]::Exit($fileLock)
    }

    if ($urlPath -eq "/api/save-order" -and $method -eq "POST") {
      try {
        $newOrder = $body | ConvertFrom-Json
        [System.Threading.Monitor]::Enter($fileLock)
        try {
          $existingTxt = [System.IO.File]::ReadAllText($ordersFile, [System.Text.Encoding]::UTF8)
          $existing = if ([string]::IsNullOrWhiteSpace($existingTxt)) { @() } else { @($existingTxt | ConvertFrom-Json) }
          $updated = @($newOrder) + @($existing)
          $json = if ($updated.Count -eq 0) {
            "[]"
          } elseif ($updated.Count -eq 1) {
            "[" + ($updated[0] | ConvertTo-Json -Depth 15) + "]"
          } else {
            $updated | ConvertTo-Json -Depth 15
          }
          [System.IO.File]::WriteAllText($ordersFile, $json, $utf8NoBom)
        } finally {
          [System.Threading.Monitor]::Exit($fileLock)
        }
        Send-Json $stream 200 @{ success = $true; order = $newOrder }
      } catch {
        Send-Json $stream 500 @{ success = $false; error = $_.Exception.Message }
      }
      return
    }

    if ($urlPath -eq "/api/delete-order" -and $method -eq "POST") {
      try {
        $payload = $body | ConvertFrom-Json
        $orderId = [string]$payload.id
        [System.Threading.Monitor]::Enter($fileLock)
        try {
          $existingTxt = [System.IO.File]::ReadAllText($ordersFile, [System.Text.Encoding]::UTF8)
          $existing = if ([string]::IsNullOrWhiteSpace($existingTxt)) { @() } else { @($existingTxt | ConvertFrom-Json) }
          $updated = @($existing | Where-Object { [string]$_.id -ne $orderId })
          $json = if ($updated.Count -eq 0) {
            "[]"
          } elseif ($updated.Count -eq 1) {
            "[" + ($updated[0] | ConvertTo-Json -Depth 15) + "]"
          } else {
            $updated | ConvertTo-Json -Depth 15
          }
          [System.IO.File]::WriteAllText($ordersFile, $json, $utf8NoBom)
        } finally {
          [System.Threading.Monitor]::Exit($fileLock)
        }
        Send-Json $stream 200 @{ success = $true; message = "Order deleted" }
      } catch {
        Send-Json $stream 500 @{ success = $false; error = $_.Exception.Message }
      }
      return
    }

    if ($urlPath -eq "/api/upload-image" -and $method -eq "POST") {
      try {
        $json = $body | ConvertFrom-Json
        $dataUri = $json.data
        $name = if ($json.name) { $json.name } else { "img_" + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + ".jpg" }
        $name = ($name -replace '[^a-zA-Z0-9_\.-]', '_').ToLowerInvariant()
        if (-not ($name -match '\.(jpg|jpeg|png|webp|gif|svg)$')) {
          $name = $name + ".jpg"
        }
        $name = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds().ToString() + "_" + $name

        if ($dataUri -match '^data:image\/[^;]+;base64,(.+)$') {
          $base64 = $matches[1]
        } else {
          $base64 = $dataUri
        }
        $imgBytes = [System.Convert]::FromBase64String($base64)
        $outPath = Join-Path $uploadDir $name
        [System.IO.File]::WriteAllBytes($outPath, $imgBytes)
        $publicUrl = "/assets/media/uploads/" + $name
        Send-Json $stream 200 @{ success = $true; url = $publicUrl }
      } catch {
        Send-Json $stream 500 @{ success = $false; error = $_.Exception.Message }
      }
      return
    }

    # Static file serving
    $relPath = [System.Uri]::UnescapeDataString($urlPath.TrimStart('/'))
    $relPath = $relPath -replace '/', '\'
    $filePath = if ([string]::IsNullOrWhiteSpace($relPath)) {
      Join-Path $Root "index.html"
    } else {
      Join-Path $Root $relPath
    }

    $fullRoot = [System.IO.Path]::GetFullPath($Root)
    $fullTarget = [System.IO.Path]::GetFullPath($filePath)
    $fullAdmin = [System.IO.Path]::GetFullPath((Join-Path $Root "data\admin.json"))
    if (-not $fullTarget.StartsWith($fullRoot, [System.StringComparison]::OrdinalIgnoreCase) -or $fullTarget.Equals($fullAdmin, [System.StringComparison]::OrdinalIgnoreCase)) {
      Send-HttpResponse $stream 403 "text/plain" ([System.Text.Encoding]::UTF8.GetBytes("Forbidden")) $method
      return
    }

    if (-not (Test-Path $fullTarget -PathType Leaf)) {
      $fullTarget = Join-Path $fullRoot "index.html"
    }

    $ext = [System.IO.Path]::GetExtension($fullTarget).ToLowerInvariant()
    $ctype = if ($mimeTypes.ContainsKey($ext)) { $mimeTypes[$ext] } else { "application/octet-stream" }
    $bytes = [System.IO.File]::ReadAllBytes($fullTarget)
    Send-HttpResponse $stream 200 $ctype $bytes $method
  } catch {
    try {
      $errBytes = [System.Text.Encoding]::UTF8.GetBytes("Server Error")
      Send-HttpResponse $stream 500 "text/plain" $errBytes "GET"
    } catch {}
  } finally {
    try { $stream.Close() } catch {}
    try { $client.Close() } catch {}
  }
}

$pool = [runspacefactory]::CreateRunspacePool(1, 32)
$pool.Open()
$activeJobs = New-Object System.Collections.ArrayList

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $Port)
$listener.Start()

$lanIps = @()
try {
  $lanIps = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -ne "127.0.0.1" -and $_.IPAddress -notlike "169.254.*" -and $_.PrefixOrigin -ne "WellKnown" } |
    Select-Object -ExpandProperty IPAddress
} catch {}

Write-Host "STYLQO cross-device concurrent server running (serving $Root)"
Write-Host "  Local PC:          http://localhost:$Port/"
foreach ($ip in $lanIps) {
  Write-Host "  Mac / Android LAN: http://${ip}:$Port/"
}

try {
  while ($true) {
    $client = $listener.AcceptTcpClient()
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($workerScript).AddArgument($client).AddArgument($shared)
    $handle = $ps.BeginInvoke()
    [void]$activeJobs.Add(@{ PS = $ps; Handle = $handle })

    for ($j = $activeJobs.Count - 1; $j -ge 0; $j--) {
      if ($activeJobs[$j].Handle.IsCompleted) {
        try { [void]$activeJobs[$j].PS.EndInvoke($activeJobs[$j].Handle) } catch {}
        try { $activeJobs[$j].PS.Dispose() } catch {}
        $activeJobs.RemoveAt($j)
      }
    }
  }
} finally {
  $listener.Stop()
  $pool.Close()
  $pool.Dispose()
}
