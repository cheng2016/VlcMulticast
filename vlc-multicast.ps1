#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Menu', 'Configure', 'Validate', 'Preview', 'Status', 'Start1', 'Start2', 'StartAll', 'Stop1', 'Stop2', 'StopAll')]
    [string]$Action = 'Menu'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Root = $PSScriptRoot
$script:ConfigPath = Join-Path $script:Root 'config.json'
$script:StatePath = Join-Path $script:Root 'state.json'
$script:LogDir = Join-Path $script:Root 'logs'
$script:LogPath = Join-Path $script:LogDir 'controller.log'
$script:StateUnsafe = $false
$script:ExitStopDone = $false

function Write-RunLog([string]$Level, [string]$Message) {
    try {
        if (-not [System.IO.Directory]::Exists($script:LogDir)) {
            [void][System.IO.Directory]::CreateDirectory($script:LogDir)
        }
        $line = '{0} {1} {2}{3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level.PadRight(5), $Message, [Environment]::NewLine
        $mutex = New-Object System.Threading.Mutex($false, 'Local\VlcMulticastControllerLog')
        $held = $false
        try {
            try { $held = $mutex.WaitOne(2000) } catch [System.Threading.AbandonedMutexException] { $held = $true }
            [System.IO.File]::AppendAllText($script:LogPath, $line, [System.Text.Encoding]::UTF8)
        } finally {
            if ($held) { $mutex.ReleaseMutex() }
            $mutex.Dispose()
        }
    } catch { }
}

function Read-JsonFile([string]$Path) {
    try {
        $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        return ($text | ConvertFrom-Json)
    } catch {
        throw "无法读取 JSON：$Path。原文件未覆盖。$($_.Exception.Message)"
    }
}

function Save-JsonFile([string]$Path, $Value) {
    $temp = Join-Path $script:Root ([System.IO.Path]::GetRandomFileName())
    try {
        $json = ConvertTo-Json -InputObject $Value -Depth 10
        [System.IO.File]::WriteAllText($temp, $json, (New-Object System.Text.UTF8Encoding($true)))
        if ([System.IO.File]::Exists($Path)) {
            # PowerShell 5.1 将普通 $null 字符串实参转成空串；NullString 才能传递 .NET null。
            [System.IO.File]::Replace($temp, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [System.IO.File]::Move($temp, $Path)
        }
    } finally {
        if ([System.IO.File]::Exists($temp)) { [System.IO.File]::Delete($temp) }
    }
}

function Write-State {
    try { Save-JsonFile $script:StatePath $script:State }
    catch {
        $script:StateUnsafe = $true
        Write-RunLog 'ERROR' "状态保存失败 path=$script:StatePath error=$($_.Exception.Message)"
        throw
    }
}

function Assert-Fields($Object, [string[]]$Fields, [string]$Label) {
    if ($null -eq $Object) { throw "$Label 不能为空。" }
    foreach ($field in $Fields) {
        if ($null -eq $Object.PSObject.Properties[$field]) { throw "$Label 缺少字段：$field" }
    }
}

function Assert-Text($Value, [string]$Label) {
    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value) -or $Value -match '[\x00-\x1f\x7f]') {
        throw "$Label 必须是非空文本，且不能包含控制字符。"
    }
}

function Get-Integer($Value, [int]$Minimum, [int]$Maximum, [string]$Label) {
    $number = 0
    if ([string]$Value -notmatch '^\d+$' -or -not [int]::TryParse([string]$Value, [ref]$number) -or
        $number -lt $Minimum -or $number -gt $Maximum) { throw "$Label 必须是 $Minimum 到 $Maximum 的整数。" }
    return $number
}

function Get-CheckedPath($Value, [string]$Extension, [string]$Label) {
    Assert-Text $Value $Label
    if (-not [System.IO.Path]::IsPathRooted($Value)) { throw "$Label 必须填写完整绝对路径。" }
    $path = [System.IO.Path]::GetFullPath($Value)
    if (-not [System.IO.File]::Exists($path)) { throw "$Label 不存在：$path" }
    if ([System.IO.Path]::GetExtension($path) -ine $Extension) { throw "$Label 必须是 $Extension 文件。" }
    $handle = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $handle.Dispose()
    return $path
}

function Resolve-InstalledVlcPath {
    foreach ($candidate in @(
            'C:\Program Files\VideoLAN\VLC\vlc.exe',
            'C:\Program Files (x86)\VideoLAN\VLC\vlc.exe'
        )) {
        if ([System.IO.File]::Exists($candidate)) { return $candidate }
    }
    # macOS 请使用 ./vlc-multicast.sh，不要在 Windows PowerShell 里填 Mac 路径。
    return ''
}

function Get-CheckedConfig($Config = $null) {
    if ($null -eq $Config) { $Config = Read-JsonFile $script:ConfigPath }
    Assert-Fields $config @('schemaVersion', 'vlcPath', 'ttl', 'networkConfirmed', 'streams') '配置'
    if ($config.schemaVersion -ne 1) { throw '不支持此配置版本。' }
    if ($config.networkConfirmed -isnot [bool] -or -not $config.networkConfirmed) {
        throw '组地址尚未确认。请选择 C 配置，确认示例地址已替换或可在客户网络使用后再启动。'
    }
    if ([string]::IsNullOrWhiteSpace($config.vlcPath)) {
        $detected = Resolve-InstalledVlcPath
        if ($detected) {
            $config.vlcPath = $detected
            Write-Host "未配置 vlcPath，已自动使用本机安装：$detected"
            Write-RunLog 'INFO' "自动探测 VLC path=$detected"
        } else {
            throw '尚未配置 VLC。请在 config.json 填写本机已安装的 vlc.exe 完整路径，或菜单选 C 配置。本目录不再内置播放器。'
        }
    }
    $config.vlcPath = Get-CheckedPath $config.vlcPath '.exe' 'VLC 路径'
    if ([System.IO.Path]::GetFileName($config.vlcPath) -ine 'vlc.exe') { throw 'VLC 路径必须指向 vlc.exe。' }
    $config.ttl = Get-Integer $config.ttl 1 255 'TTL'
    if ($config.streams -isnot [array] -or $config.streams.Count -ne 2) { throw '配置必须包含两路 streams。' }
    $ids = @()
    $groups = @()
    foreach ($stream in $config.streams) {
        Assert-Fields $stream @('id', 'name', 'file', 'group', 'port') '频道'
        $stream.id = Get-Integer $stream.id 1 2 '频道 ID'
        if ($ids -contains $stream.id) { throw '频道 ID 必须分别是 1、2。' }
        $ids += $stream.id
        Assert-Text $stream.name '频道名'
        $stream.file = Get-CheckedPath $stream.file '.ts' "频道$($stream.id)素材"
        Assert-Text $stream.group '组地址'
        if ($stream.group -notmatch '^239\.\d{1,3}\.\d{1,3}\.\d{1,3}$') { throw '组地址必须为 239.x.x.x。' }
        foreach ($part in $stream.group.Split('.')) { $null = Get-Integer $part 0 255 'IP 地址段' }
        $stream.group = ($stream.group.Split('.') | ForEach-Object { [int]$_ }) -join '.'
        if ($groups -contains $stream.group) { throw '两路必须使用不同组地址。' }
        $groups += $stream.group
        $stream.port = Get-Integer $stream.port 1 65535 'UDP 端口'
    }
    return $config
}

# Start-Process 在 Windows PowerShell 5.1 中会拼接 ArgumentList；这里显式编码每个参数。
# 按 Windows 引号规则加倍引号前及结尾的反斜杠，不经 cmd / Invoke-Expression。
function ConvertTo-WindowsArgument([AllowEmptyString()][string]$Value) {
    if ($Value -match '[\x00-\x1f\x7f]') { throw '参数不能含控制字符。' }
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Get-VlcArguments($Config, $Stream, [string]$Destination) {
    $output = '#std{access=udp,mux=ts,dst=' + $Destination + '}'
    # 使用本机安装的 VLC；--ignore-config 避免读取用户偏好，不依赖目录内 vlcrc。
    $values = @('--intf=dummy', '--dummy-quiet', '--ignore-config', '--no-media-library',
        '--no-one-instance', '--loop', '--sout-keep', "--ttl=$($Config.ttl)", "--sout=$output", $Stream.file)
    return (($values | ForEach-Object { ConvertTo-WindowsArgument $_ }) -join ' ')
}

function Read-State {
    if (-not [System.IO.File]::Exists($script:StatePath)) {
        return [pscustomobject]@{ schemaVersion = 1; records = @() }
    }
    $state = Read-JsonFile $script:StatePath
    Assert-Fields $state @('schemaVersion', 'records') '状态'
    if ($state.schemaVersion -ne 1 -or $state.records -isnot [array]) { throw '状态格式无效，拒绝自动接管进程。' }
    $ids = @()
    foreach ($record in $state.records) {
        Assert-Fields $record @('id', 'phase', 'pid', 'startTicks', 'exe', 'commandLine', 'arguments', 'file', 'group', 'port', 'localPort', 'sendInterface', 'relayPid', 'relayCommandLine') '进程记录'
        $id = Get-Integer $record.id 1 2 '状态频道 ID'
        if ($ids -contains $id) { throw '状态中有重复频道，拒绝自动接管进程。' }
        $ids += $id
        if ($record.phase -notin @('Pending', 'Running')) { throw '状态阶段无效。' }
        Assert-Text $record.exe '状态 EXE'
        Assert-Text $record.arguments '状态参数'
        $null = Get-Integer $record.localPort 1 65535 '状态本地端口'
        Assert-Text $record.sendInterface '状态发送网卡 IP'
        if ($record.phase -eq 'Running') {
            $null = Get-Integer $record.pid 1 ([int]::MaxValue) '状态 PID'
            $ticks = 0L
            if (-not [long]::TryParse([string]$record.startTicks, [ref]$ticks) -or $ticks -le 0) { throw '状态创建时间无效。' }
            Assert-Text $record.commandLine '状态命令行'
            $null = Get-Integer $record.relayPid 1 ([int]::MaxValue) '状态中继 PID'
            Assert-Text $record.relayCommandLine '状态中继命令行'
        }
    }
    return $state
}

function Get-Record([int]$Channel) {
    return ($script:State.records | Where-Object { $_.id -eq $Channel } | Select-Object -First 1)
}

function Remove-Record([int]$Channel) {
    $script:State.records = @($script:State.records | Where-Object { $_.id -ne $Channel })
    Write-State
}

# 返回的是已打开并核验的同一进程对象，调用方负责 Dispose。
# 有记录但归属无法核实时一律拒绝停止/重复启动；PID 不能单独作为归属证据。
function Get-OwnedProcess($Record) {
    if ($Record.phase -eq 'Pending') { throw '存在未完成启动记录，请人工核对 VLC；不会自动接管、重启或删除记录。' }
    $process = $null
    try { $process = [System.Diagnostics.Process]::GetProcessById([int]$Record.pid) }
    catch [System.ArgumentException] { return $null }
    try {
        $null = $process.Handle
        if ($process.HasExited) { $process.Dispose(); return $null }
        if ($process.StartTime.ToUniversalTime().Ticks.ToString() -cne [string]$Record.startTicks) {
            throw 'PID 已被复用，拒绝操作此进程。请人工核对状态。'
        }
        $info = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $($Record.pid)"
        if ($process.HasExited) { $process.Dispose(); return $null }
        if ($null -eq $info -or [string]::IsNullOrWhiteSpace($info.ExecutablePath) -or
            [string]::IsNullOrWhiteSpace($info.CommandLine)) { throw '无法读取进程归属，拒绝操作。' }
        if ($info.ExecutablePath -ine $Record.exe -or $info.CommandLine -cne $Record.commandLine) {
            Write-RunLog 'ERROR' "进程归属不符 channel=$($Record.id) pid=$($Record.pid) exe=$($info.ExecutablePath)"
            throw '可执行文件或命令行与记录不符，拒绝操作。'
        }
        return $process
    } catch {
        if ($null -ne $process) { $process.Dispose() }
        Write-RunLog 'ERROR' "确认进程归属失败 channel=$($Record.id) pid=$($Record.pid) error=$($_.Exception.Message)"
        throw
    }
}

function Assert-StateSafe {
    if ($script:StateUnsafe) { throw '状态保存失败，本次会话已禁止启停。请先处理磁盘或权限问题并人工核对进程。' }
}

# Find-NetRoute 不能解析 224.0.0.0/4。Windows 会在所有网卡上放一条同样的组播路由，
# 实际出口是接口度量最小的那张，常落到 Wi-Fi Direct 虚拟网卡。这里只选择带默认网关的局域网网卡。
# 启动时会在控制台/日志标明「有线」或「无线」，避免只看网卡名分不清。
function Get-AdapterLinkKind($Adapter) {
    if ($null -eq $Adapter) {
        return [pscustomobject]@{ Kind = '未知'; Label = '未知'; Media = ''; Physical = ''; Description = '' }
    }
    $name = [string]$Adapter.Name
    $desc = [string]$Adapter.InterfaceDescription
    $media = [string]$Adapter.MediaType
    $physical = [string]$Adapter.NdisPhysicalMedium
    $blob = ($name + ' ' + $desc + ' ' + $media).ToLowerInvariant()

    $kind = '未知'
    if ($blob -match 'wi-?fi\s*direct|virtual|hyper-v|vpn|vnic|tap|tun|bluetooth|蓝牙') {
        $kind = '虚拟'
    } elseif ($media -match '802\.11' -or $physical -eq '9' -or $physical -eq '1' -or
              $blob -match 'wlan|wi-?fi|wireless|802\.11|无线') {
        $kind = '无线'
    } elseif ($media -match '802\.3' -or $physical -eq '14' -or
              $blob -match 'ethernet|以太网|gbe|gigabit|realtek.*controller') {
        $kind = '有线'
    }

    return [pscustomobject]@{
        Kind        = $kind
        Label       = $kind
        Media       = $media
        Physical    = $physical
        Description = $desc
    }
}

function Write-NetworkSnapshot([string]$Reason) {
    Write-RunLog 'INFO' "网络快照开始 reason=$Reason"
    try {
        foreach ($adapter in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
            $ips = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                ForEach-Object { $_.IPAddress })
            $gateways = @(Get-NetRoute -InterfaceIndex $adapter.ifIndex -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                ForEach-Object { $_.NextHop })
            $metric = ''
            try { $metric = [string](Get-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction Stop).InterfaceMetric } catch { }
            $link = Get-AdapterLinkKind $adapter
            Write-RunLog 'INFO' ("NET adapter name={0} index={1} status={2} linkKind={3} media={4} physical={5} link={6} metric={7} ipv4={8} gateway={9} desc={10}" -f `
                $adapter.Name, $adapter.ifIndex, $adapter.Status, $link.Kind, $link.Media, $link.Physical, $adapter.LinkSpeed, $metric, ($ips -join ','), ($gateways -join ','), $link.Description)
        }
        $routes = @(Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.DestinationPrefix -eq '0.0.0.0/0' -or $_.DestinationPrefix -eq '224.0.0.0/4' })
        foreach ($route in $routes) {
            Write-RunLog 'INFO' ("NET route dest={0} nexthop={1} if={2} index={3} routeMetric={4} ifMetric={5}" -f `
                $route.DestinationPrefix, $route.NextHop, $route.InterfaceAlias, $route.InterfaceIndex, $route.RouteMetric, $route.InterfaceMetric)
        }
    } catch {
        Write-RunLog 'ERROR' "网络快照失败 error=$($_.Exception.Message)"
    }
}

function Get-UdpLocalAddress([string]$Group, [int]$Port) {
    $socket = New-Object System.Net.Sockets.Socket(
        [System.Net.Sockets.AddressFamily]::InterNetwork,
        [System.Net.Sockets.SocketType]::Dgram,
        [System.Net.Sockets.ProtocolType]::Udp)
    try {
        $socket.Connect($Group, $Port)
        return $socket.LocalEndPoint.Address.ToString()
    } catch {
        Write-RunLog 'WARN' "系统组播出口探测失败 group=$Group port=$Port error=$($_.Exception.Message)"
        return ''
    } finally { $socket.Dispose() }
}

function Get-LanSendAddress {
    $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
        Sort-Object RouteMetric, InterfaceMetric)
    if ($routes.Count -eq 0) { Write-RunLog 'WARN' '没有 IPv4 默认路由，无法选择发送网卡。' }
    foreach ($route in $routes) {
        if ([string]::IsNullOrWhiteSpace([string]$route.NextHop) -or $route.NextHop -eq '0.0.0.0') {
            Write-RunLog 'INFO' "跳过默认路由 index=$($route.InterfaceIndex) 原因=下一跳为空"
            continue
        }
        $adapter = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
        if ($null -eq $adapter -or [string]$adapter.Status -ne 'Up') {
            Write-RunLog 'INFO' "跳过默认路由 index=$($route.InterfaceIndex) nexthop=$($route.NextHop) 原因=网卡不存在或未连接"
            continue
        }
        $alias = [string]$adapter.Name
        if ([string]::IsNullOrWhiteSpace($alias)) { $alias = [string]$route.InterfaceAlias }
        # 只用该网卡当前地址，避免 Find-NetRoute 在多网卡/VPN 下返回过期或无关 IP。
        $addr = Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue |
            Where-Object {
                $_.IPAddress -notlike '169.254.*' -and
                $_.IPAddress -ne '127.0.0.1' -and
                $_.PrefixOrigin -ne 'WellKnown'
            } |
            Sort-Object -Property @{ Expression = { if ($_.PrefixOrigin -eq 'Dhcp') { 0 } elseif ($_.PrefixOrigin -eq 'Manual') { 1 } else { 2 } } } |
            Select-Object -First 1
        if ($null -eq $addr -or [string]::IsNullOrWhiteSpace([string]$addr.IPAddress)) {
            Write-RunLog 'INFO' "跳过网卡 $alias index=$($route.InterfaceIndex) 原因=没有可用 IPv4"
            continue
        }
        $ip = [string]$addr.IPAddress
        if ($ip -like '169.254.*') { continue }
        $link = Get-AdapterLinkKind $adapter
        Write-RunLog 'INFO' ("选中发送网卡 name={0} linkKind={1} index={2} ip={3} gateway={4} routeMetric={5} ifMetric={6} media={7} desc={8}" -f `
            $alias, $link.Kind, $route.InterfaceIndex, $ip, $route.NextHop, $route.RouteMetric, $route.InterfaceMetric, $link.Media, $link.Description)
        $line = "发送网卡：[$($link.Kind)] $alias，IP=$ip，网关=$($route.NextHop)，链路=$($adapter.LinkSpeed)。"
        if ($link.Kind -eq '无线') {
            Write-Host $line -ForegroundColor Yellow
            Write-Host '当前走无线：组播更容易卡、也更容易把 WiFi/路由打满；有线插入后请停止再重新启动推流。' -ForegroundColor Yellow
        } elseif ($link.Kind -eq '有线') {
            Write-Host $line -ForegroundColor Green
        } else {
            Write-Host $line -ForegroundColor Yellow
            Write-Host "当前网卡类型=$($link.Kind)（$($link.Description)），请确认不是虚拟网卡/热点。" -ForegroundColor Yellow
        }
        return [pscustomobject]@{
            InterfaceAlias = $alias
            IPAddress      = $ip
            InterfaceIndex = [int]$route.InterfaceIndex
            LinkKind       = [string]$link.Kind
            LinkSpeed      = [string]$adapter.LinkSpeed
            Description    = [string]$link.Description
        }
    }
    Write-RunLog 'ERROR' '没有找到带默认网关且已连接的发送网卡。'
    return $null
}

function Get-RelayScriptPath { Join-Path $script:Root 'udp-relay.ps1' }

function Get-LocalRelayPort([int]$Channel) { return 56000 + $Channel }

function Get-RelayLogPath([int]$LocalPort) { Join-Path $script:LogDir ("relay-" + $LocalPort + ".log") }

function Get-RelayArgumentList($Stream, [int]$LocalPort, [string]$InterfaceIP, [int]$Ttl) {
    $relay = Get-RelayScriptPath
    return @(
        '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $relay,
        '-Group', ([string]$Stream.group),
        '-Port', ([string][int]$Stream.port),
        '-LocalPort', ([string]$LocalPort),
        '-InterfaceIP', $InterfaceIP,
        '-Ttl', ([string]$Ttl),
        '-LogPath', (Get-RelayLogPath $LocalPort)
    )
}

function Stop-OwnedRelay($Record) {
    if ($null -eq $Record -or $null -eq $Record.PSObject.Properties['relayPid']) { return }
    $relayPid = 0
    if (-not [int]::TryParse([string]$Record.relayPid, [ref]$relayPid) -or $relayPid -le 0) { return }
    $process = $null
    try { $process = [System.Diagnostics.Process]::GetProcessById($relayPid) }
    catch [System.ArgumentException] { return }
    try {
        if ($process.HasExited) { return }
        $info = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $relayPid"
        if ($null -eq $info -or [string]::IsNullOrWhiteSpace($info.CommandLine)) { return }
        if ($null -ne $Record.PSObject.Properties['relayCommandLine'] -and
            -not [string]::IsNullOrWhiteSpace([string]$Record.relayCommandLine) -and
            $info.CommandLine -cne [string]$Record.relayCommandLine) { return }
        $process.Kill()
        $null = $process.WaitForExit(5000)
    } finally {
        if ($null -ne $process) { $process.Dispose() }
    }
}

function Start-Channel($Config, [int]$Channel) {
    Assert-StateSafe
    $old = Get-Record $Channel
    if ($null -ne $old) {
        $owned = Get-OwnedProcess $old
        if ($null -ne $owned) {
            try {
                Write-Host "频道$Channel 进程已运行，PID=$($owned.Id)，不重复启动。"
                Write-RunLog 'INFO' "频道$Channel 已在运行，跳过启动 pid=$($owned.Id) relay=$($old.relayPid)"
            }
            finally { $owned.Dispose() }
            return
        }
        Stop-OwnedRelay $old
        Remove-Record $Channel
    }
    $stream = $Config.streams | Where-Object { $_.id -eq $Channel } | Select-Object -First 1
    Write-NetworkSnapshot "启动频道$Channel"
    $lan = $null
    try { $lan = Get-LanSendAddress } catch {
        Write-RunLog 'ERROR' "查询发送网卡失败 channel=$Channel error=$($_.Exception.Message)"
        $lan = $null
    }
    if ($null -eq $lan) { throw '没有找到带默认网关的发送网卡，无法强制组播出口。' }
    $probed = Get-UdpLocalAddress $stream.group ([int]$stream.port)
    if ($probed -and $probed -ne $lan.IPAddress) {
        Write-Host "注意：系统默认组播出口是 $probed，已强制改为[$($lan.LinkKind)] $($lan.InterfaceAlias) $($lan.IPAddress) 发送。" -ForegroundColor Yellow
        Write-RunLog 'WARN' "系统默认组播出口与所选网卡不一致 channel=$Channel group=$($stream.group) system=$probed chosen=$($lan.IPAddress) linkKind=$($lan.LinkKind)。将由中继强制从所选网卡发出。"
    } elseif ($probed) {
        Write-RunLog 'INFO' "系统默认组播出口 channel=$Channel group=$($stream.group) system=$probed linkKind=$($lan.LinkKind)"
    }
    if (-not [System.IO.File]::Exists((Get-RelayScriptPath))) { throw '缺少 udp-relay.ps1，无法启动组播中继。' }

    # Windows 上 VLC 不能可靠指定 IPv4 组播网卡；热点虚拟网卡常抢走出口。
    # 先发到本机 UDP，再由中继用 MulticastInterface 从所选局域网网卡（有线优先于无线）发出。不改系统路由。
    $localPort = Get-LocalRelayPort $Channel
    $destination = '127.0.0.1:' + $localPort
    $arguments = Get-VlcArguments $Config $stream $destination
    $relayArgs = Get-RelayArgumentList $stream $localPort $lan.IPAddress ([int]$Config.ttl)
    $record = [pscustomobject]@{
        id = $Channel; phase = 'Pending'; pid = 0; startTicks = ''; exe = $Config.vlcPath
        commandLine = ''; arguments = $arguments; file = $stream.file; group = $stream.group; port = $stream.port
        localPort = $localPort; sendInterface = $lan.IPAddress; sendInterfaceAlias = $lan.InterfaceAlias
        sendLinkKind = $lan.LinkKind; sendLinkSpeed = $lan.LinkSpeed; relayPid = 0; relayCommandLine = ''
    }
    $script:State.records += $record
    Write-State
    $relay = $null
    $process = $null
    try {
        $relayArgumentString = (($relayArgs | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' ')
        $relay = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
            -ArgumentList $relayArgumentString -WorkingDirectory $script:Root -WindowStyle Hidden -PassThru
        $null = $relay.Handle
        Start-Sleep -Milliseconds 800
        if ($relay.HasExited) {
            $relayLog = Get-RelayLogPath $localPort
            $relayDetail = ''
            if ([System.IO.File]::Exists($relayLog)) { $relayDetail = [System.IO.File]::ReadAllText($relayLog) }
            Write-RunLog 'ERROR' "中继立即退出 channel=$Channel pid=$($relay.Id) exit=$($relay.ExitCode) log=$relayDetail"
            throw '组播中继启动后立即退出。'
        }
        $relayInfo = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $($relay.Id)"
        if ($null -eq $relayInfo -or [string]::IsNullOrWhiteSpace($relayInfo.CommandLine)) {
            throw '无法确认组播中继归属。'
        }
        $record.relayPid = $relay.Id
        $record.relayCommandLine = $relayInfo.CommandLine
        Write-State

        $process = Start-Process -FilePath $Config.vlcPath -ArgumentList $arguments -WorkingDirectory $script:Root -PassThru
        $null = $process.Handle
        if ($process.HasExited) { throw 'VLC 启动后立即退出，可能是版本、参数或系统策略不兼容。' }
        $ticks = $process.StartTime.ToUniversalTime().Ticks.ToString()
        $info = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $($process.Id)"
        if ($process.HasExited -or $null -eq $info -or [string]::IsNullOrWhiteSpace($info.CommandLine) -or
            $info.ExecutablePath -ine $Config.vlcPath) { throw '无法确认新启动 VLC 的归属。' }
        $record.pid = $process.Id
        $record.startTicks = $ticks
        $record.commandLine = $info.CommandLine
        $record.phase = 'Running'
        Write-State
        Write-Host ("频道{0} 进程已启动，PID={1}，中继PID={2}，出口=[{3}] {4} {5}（{6}），目标={7}:{8}。" -f `
            $Channel, $process.Id, $relay.Id, $lan.LinkKind, $lan.InterfaceAlias, $lan.IPAddress, $lan.LinkSpeed, $stream.group, $stream.port)
        Write-Host '这只说明进程存在，不证明电视/EShow 已收到。'
        Write-RunLog 'INFO' ("频道{0} 已启动 vlc={1} relay={2} linkKind={3} iface={4} ip={5} link={6} group={7} port={8} local={9} ttl={10} file={11} relayLog={12}" -f `
            $Channel, $process.Id, $relay.Id, $lan.LinkKind, $lan.InterfaceAlias, $lan.IPAddress, $lan.LinkSpeed, $stream.group, $stream.port, $localPort, $Config.ttl, $stream.file, (Get-RelayLogPath $localPort))
    } catch {
        $originalError = $_.Exception.Message
        $recovered = $true
        if ($null -ne $process) {
            try {
                if (-not $process.HasExited) { $process.Kill(); $null = $process.WaitForExit(5000) }
                if (-not $process.HasExited) { $recovered = $false }
            } catch { $recovered = $false }
        }
        if ($null -ne $relay) {
            try {
                if (-not $relay.HasExited) { $relay.Kill(); $null = $relay.WaitForExit(5000) }
                if (-not $relay.HasExited) { $recovered = $false }
            } catch { $recovered = $false }
        }
        if ($recovered) {
            try {
                $script:State.records = @($script:State.records | Where-Object { $_.id -ne $Channel })
                Save-JsonFile $script:StatePath $script:State
                $script:StateUnsafe = $false
            } catch { $script:StateUnsafe = $true }
        } else { $script:StateUnsafe = $true }
        Write-RunLog 'ERROR' "频道$Channel 启动失败 recovered=$recovered stateUnsafe=$script:StateUnsafe error=$originalError"
        throw "频道$Channel 启动失败：$originalError。未确认回收或状态保存失败时，需人工核对。"
    } finally {
        if ($null -ne $process) { $process.Dispose() }
        if ($null -ne $relay) { $relay.Dispose() }
    }
}

function Stop-Channel([int]$Channel) {
    Assert-StateSafe
    $record = Get-Record $Channel
    if ($null -eq $record) { Write-Host "频道$Channel 没有本工具的进程记录，不操作其他 VLC。"; Write-RunLog 'INFO' "停止频道$Channel：无记录"; return }
    $process = $null
    try { $process = Get-OwnedProcess $record }
    catch {
        Stop-OwnedRelay $record
        throw
    }
    if ($null -eq $process) {
        Stop-OwnedRelay $record
        Remove-Record $Channel
        Write-Host "频道$Channel 进程已退出。"
        return
    }
    try {
        if (-not $process.HasExited) { $process.Kill(); $null = $process.WaitForExit(5000) }
        if (-not $process.HasExited) { throw '进程尚未退出，保留状态记录。' }
        Stop-OwnedRelay $record
        Remove-Record $Channel
        Write-Host "频道$Channel 已停止，其他 VLC 不受影响。"
        Write-RunLog 'INFO' "频道$Channel 已停止 vlc=$($record.pid) relay=$($record.relayPid)"
    } finally { $process.Dispose() }
}

function Show-Status {
    foreach ($channel in @(1, 2)) {
        $record = Get-Record $channel
        if ($null -eq $record) { Write-Host "频道$channel：无本工具记录。"; continue }
        $process = $null
        try {
            $process = Get-OwnedProcess $record
            if ($null -eq $process) {
                Write-Host "频道$channel：记录的进程已退出。"
                Write-RunLog 'WARN' "状态查询 频道$channel 记录的 VLC 已退出 pid=$($record.pid) relay=$($record.relayPid)"
            }
            else {
                $linkKind = '未知'
                $ifaceAlias = ''
                $linkSpeed = ''
                try { if ($record.PSObject.Properties['sendLinkKind'] -and $record.sendLinkKind) { $linkKind = [string]$record.sendLinkKind } } catch { }
                try { if ($record.PSObject.Properties['sendInterfaceAlias'] -and $record.sendInterfaceAlias) { $ifaceAlias = [string]$record.sendInterfaceAlias } } catch { }
                try { if ($record.PSObject.Properties['sendLinkSpeed'] -and $record.sendLinkSpeed) { $linkSpeed = [string]$record.sendLinkSpeed } } catch { }
                $egress = "出口=[$linkKind]"
                if ($ifaceAlias) { $egress += " $ifaceAlias" }
                $egress += " $($record.sendInterface)"
                if ($linkSpeed) { $egress += " ($linkSpeed)" }
                Write-Host "频道$channel：进程运行，PID=$($process.Id)，目标=$($record.group):$($record.port)，$egress。"
                $relayAlive = $false
                try { $null = Get-Process -Id ([int]$record.relayPid) -ErrorAction Stop; $relayAlive = $true } catch { }
                Write-RunLog 'INFO' "状态查询 频道$channel vlc=$($process.Id) relay=$($record.relayPid) relayAlive=$relayAlive group=$($record.group) port=$($record.port) linkKind=$linkKind iface=$ifaceAlias ip=$($record.sendInterface)"
                if (-not $relayAlive) {
                    Write-Host "频道$channel：中继已退出，组播可能中断。" -ForegroundColor Red
                    Write-RunLog 'ERROR' "频道$channel 中继不在运行，组播可能已中断。relay=$($record.relayPid) log=$(Get-RelayLogPath ([int]$record.localPort))"
                }
            }
        } catch { Write-Host "频道$channel：无法安全确认。$($_.Exception.Message)" -ForegroundColor Yellow }
        finally { if ($null -ne $process) { $process.Dispose() } }
    }
    Write-Host '状态仅检查进程，不检查网络发包或接收端画面。'
}

function Read-Setting([string]$Label, [string]$Current) {
    $value = Read-Host "$Label [$Current]（回车保留）"
    if ([string]::IsNullOrWhiteSpace($value)) { return $Current }
    return $value.Trim().Trim('"')
}

function Configure-Streams {
    Assert-StateSafe
    if ($script:State.records.Count -gt 0) { throw '请先停止并清理两路受管进程记录，再修改配置。遗留记录须人工核对。' }
    $config = Read-JsonFile $script:ConfigPath
    Assert-Fields $config @('schemaVersion', 'vlcPath', 'ttl', 'networkConfirmed', 'streams') '配置'
    if ($config.schemaVersion -ne 1 -or $config.streams -isnot [array] -or $config.streams.Count -ne 2) { throw '配置模板格式不正确，原文件未覆盖。' }
    if ([string]::IsNullOrWhiteSpace($config.vlcPath)) {
        $detected = Resolve-InstalledVlcPath
        if ($detected) { $config.vlcPath = $detected }
    }
    Write-Host '请填写本机已安装的 VLC（vlc.exe）。本工具不再附带播放器。'
    $config.vlcPath = Read-Setting 'VLC 完整路径（vlc.exe）' $config.vlcPath
    foreach ($stream in $config.streams) {
        Assert-Fields $stream @('id', 'name', 'file', 'group', 'port') '频道'
        $stream.file = Read-Setting "频道$($stream.id) TS 完整路径" $stream.file
        $stream.group = Read-Setting "频道$($stream.id) 组地址（模板值仅为示例）" $stream.group
        $stream.port = Get-Integer (Read-Setting "频道$($stream.id) UDP 端口" ([string]$stream.port)) 1 65535 'UDP 端口'
    }
    Write-Host 'TTL 默认 1，同一链路使用。跨路由及多网卡请先与网络管理员确认。'
    $config.ttl = Get-Integer (Read-Setting 'TTL' ([string]$config.ttl)) 1 255 'TTL'
    Write-Host '请确认上述组地址允许在客户网络使用且未与其他流冲突。脚本不能判断地址是否被占用。'
    $config.networkConfirmed = ((Read-Host '输入 YES 确认网络地址，其他输入表示未确认') -ceq 'YES')
    if ($config.networkConfirmed) { $config = Get-CheckedConfig $config }
    Save-JsonFile $script:ConfigPath $config
    Write-Host '配置已保存；保存配置不启动 VLC。'
    if ($config.networkConfirmed) { Write-Host '路径和配置检查通过，编码兼容性及发包未验证。' }
}

function Show-Preview {
    $config = Get-CheckedConfig
    $version = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($config.vlcPath).FileVersion
    Write-Host "VLC 文件版本：$version（未运行 VLC）"
    foreach ($stream in $config.streams) {
        Write-Host "频道$($stream.id)："
        $previewDest = '127.0.0.1:' + (Get-LocalRelayPort ([int]$stream.id))
        Write-Host ((ConvertTo-WindowsArgument $config.vlcPath) + ' ' + (Get-VlcArguments $config $stream $previewDest))
        Write-Host "实际组播目标：$($stream.group):$($stream.port)（经本机中继从默认网关网卡发出）。"
        Write-Host "VLC 接收示例：udp://@$($stream.group):$($stream.port)；EShow 使用其支持的组播 URL 格式。"
    }
    Write-Host '只显示参数，没有启动进程或发包。不转码；循环边界不保证无缝。'
}

function Start-RateConsole {
    $script:RateFlag = [hashtable]::Synchronized(@{ Stop = $false })
    $power = [powershell]::Create()
    $power.Runspace = [runspacefactory]::CreateRunspace()
    $power.Runspace.Open()
    $script:RatePowerShell = $power
    [void]$power.AddScript({
        param($LogDir, $Flag)
        $seen = @{}
        while (-not $Flag.Stop) {
            Start-Sleep -Seconds 5
            if ($Flag.Stop) { break }
            $files = @(Get-ChildItem -LiteralPath $LogDir -Filter 'relay-*.log' -ErrorAction SilentlyContinue)
            $parts = @()
            $bad = $false
            foreach ($file in $files) {
                $line = ''
                try { $line = @(Get-Content -LiteralPath $file.FullName -Tail 1 -ErrorAction Stop)[0] } catch { continue }
                if ($line -notmatch 'group=(\S+).*mbps=([0-9.]+).*send_errors=(\d+)') { continue }
                $stamp = $line.Substring(0, [Math]::Min(23, $line.Length))
                if ($seen[$Matches[1]] -eq $stamp) { continue }
                $seen[$Matches[1]] = $stamp
                $mbps = [double]$Matches[2]
                $errors = [int]$Matches[3]
                if ($errors -gt 0 -or $mbps -lt 0.5) { $bad = $true }
                $parts += ('{0} {1:N2} Mbps，错误 {2}' -f $Matches[1], $mbps, $errors)
            }
            if ($parts.Count -eq 0) { continue }
            $text = '[{0}] 发送 {1}' -f (Get-Date -Format 'HH:mm:ss'), ($parts -join ' | ')
            $previous = [Console]::ForegroundColor
            try {
                if ($bad) { [Console]::ForegroundColor = 'Yellow' }
                [Console]::Out.WriteLine($text)
            } finally { [Console]::ForegroundColor = $previous }
        }
    }).AddArgument($script:LogDir).AddArgument($script:RateFlag)
    $script:RateHandle = $power.BeginInvoke()
}

function Stop-RateConsole {
    if ($null -eq $script:RateFlag) { return }
    $script:RateFlag.Stop = $true
    $power = $script:RatePowerShell
    if ($null -eq $power) { return }
    try { $power.Stop() } catch { }
    try { if ($null -ne $power.Runspace) { $power.Runspace.Close() } } catch { }
    try { $power.Dispose() } catch { }
    $script:RatePowerShell = $null
}

function Register-ControllerCloseHandler {
    if (-not ('VlcConsoleLifetime' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;

public static class VlcConsoleLifetime {
    public static string StatePath;
    static Handler _keepAlive;
    delegate bool Handler(int signal);
    [DllImport("Kernel32")] static extern bool SetConsoleCtrlHandler(Handler handler, bool add);

    public static void Install() {
        _keepAlive = OnSignal;
        SetConsoleCtrlHandler(_keepAlive, true);
    }

    static bool OnSignal(int signal) {
        // 0 Ctrl+C，1 Ctrl+Break，2 关闭控制台，5 注销，6 关机
        if (signal == 0 || signal == 1 || signal == 2 || signal == 5 || signal == 6) StopFromState();
        return false;
    }

    public static void StopFromState() {
        try {
            if (string.IsNullOrEmpty(StatePath) || !File.Exists(StatePath)) return;
            string text = File.ReadAllText(StatePath);
            Kill(text, "pid", "vlc");
            Kill(text, "relayPid", "powershell");
            Kill(text, "relayPid", "pwsh");
        } catch { }
    }

    static void Kill(string text, string field, string processName) {
        var matches = Regex.Matches(text, "\"" + field + "\"\\s*:\\s*(\\d+)");
        foreach (Match match in matches) {
            int pid;
            if (!int.TryParse(match.Groups[1].Value, out pid) || pid <= 0) continue;
            try {
                var process = Process.GetProcessById(pid);
                if (!process.ProcessName.Equals(processName, StringComparison.OrdinalIgnoreCase)) continue;
                process.Kill();
                process.WaitForExit(800);
            } catch { }
        }
    }
}
'@
    }
    [VlcConsoleLifetime]::StatePath = $script:StatePath
    [VlcConsoleLifetime]::Install()
}

function Stop-StreamsForControllerExit {
    if ($script:ExitStopDone) { return }
    $script:ExitStopDone = $true
    Write-RunLog 'INFO' '控制窗口退出，停止全部推流'
    Write-Host '正在停止全部推流...'
    foreach ($channel in @(1, 2)) {
        try { Stop-Channel $channel }
        catch {
            Write-RunLog 'ERROR' "退出时停止频道$channel 失败：$($_.Exception.Message)"
            Write-Host $_.Exception.Message -ForegroundColor Red
        }
    }
    if ('VlcConsoleLifetime' -as [type]) { [VlcConsoleLifetime]::StopFromState() }
}

function Invoke-Action([string]$Requested) {
    switch ($Requested) {
        'Configure' { Configure-Streams }
        'Validate' { $null = Get-CheckedConfig; Write-Host '配置静态检查通过；未运行 VLC、未发包。' }
        'Preview' { Show-Preview }
        'Status' { Show-Status }
        'Start1' { Start-Channel (Get-CheckedConfig) 1 }
        'Start2' { Start-Channel (Get-CheckedConfig) 2 }
        'StartAll' {
            $config = Get-CheckedConfig
            $failed = $false
            foreach ($channel in @(1, 2)) {
                try { Start-Channel $config $channel }
                catch { $failed = $true; Write-RunLog 'ERROR' "StartAll 频道$channel $($_.Exception.Message)"; Write-Host $_.Exception.Message -ForegroundColor Red }
            }
            Show-Status
            if ($failed) { throw '至少一路启动未完成；已运行的另一条路保持原状，请查看上述逐路结果。' }
        }
        'Stop1' { Stop-Channel 1 }
        'Stop2' { Stop-Channel 2 }
        'StopAll' {
            $failed = $false
            foreach ($channel in @(1, 2)) {
                try { Stop-Channel $channel }
                catch { $failed = $true; Write-RunLog 'ERROR' "StopAll 频道$channel $($_.Exception.Message)"; Write-Host $_.Exception.Message -ForegroundColor Red }
            }
            Show-Status
            if ($failed) { throw '至少一路停止未完成；未核验归属的进程没有操作，请查看上述逐路结果。' }
        }
    }
}

$mutex = $null
$locked = $false
$exitCode = 0
try {
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $hash.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($script:Root.ToLowerInvariant() + '|' + $sid))
        $key = [System.BitConverter]::ToString($bytes).Replace('-', '')
    } finally { $hash.Dispose() }
    $mutex = New-Object System.Threading.Mutex($false, "Global\VlcMulticast.$key")
    try { $locked = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw '此目录的控制器已打开，请使用原窗口，避免重复启动。' }
    $script:State = Read-State
    Write-RunLog 'INFO' "控制器启动 action=$Action pid=$PID"
    if ($Action -ne 'Menu') { Invoke-Action $Action }
    else {
        Write-Host 'VLC 双路 MPEG-TS / UDP 组播控制器'
        Write-Host '使用本机已安装的 VLC 推流；在 config.json 配置 vlcPath 与素材路径。'
        Write-Host '电脑发送，电视/EShow/VLC 接收。首次请选 C 配置，或直接编辑 config.json。'
        Write-Host '启动时会标明出口是[有线]还是[无线]；插拔网线后需停止再启动才会切换。'
        Write-Host '不改系统策略/网络/防火墙；不转码；循环不承诺无缝。'
        Register-ControllerCloseHandler
        Start-RateConsole
        Write-Host '推流过程中，窗口会每 5 秒显示各路发送速率。'
        do {
            Write-Host ''
            Write-Host '1 启动全部 | 2 停止全部 | 3 启动频道1 | 4 停止频道1'
            Write-Host '5 启动频道2 | 6 停止频道2 | S 状态 | P 参数预览 | C 配置 | 0 退出'
            Write-Host '退出或关闭本窗口会停止本工具启动的全部推流。'
            $choice = (Read-Host '选择').Trim().ToUpperInvariant()
            $map = @{ '1' = 'StartAll'; '2' = 'StopAll'; '3' = 'Start1'; '4' = 'Stop1'; '5' = 'Start2'; '6' = 'Stop2'; 'S' = 'Status'; 'P' = 'Preview'; 'C' = 'Configure' }
            if ($choice -ne '0') {
                try {
                    if ($map.ContainsKey($choice)) { Invoke-Action $map[$choice] }
                    else { Write-Host '请选择菜单中的选项。' }
                } catch { Write-RunLog 'ERROR' "菜单 action=$choice error=$($_.Exception.Message)"; Write-Host $_.Exception.Message -ForegroundColor Red }
            }
        } while ($choice -ne '0')
    }
} catch {
    Write-RunLog 'ERROR' "控制器退出 action=$Action error=$($_.Exception.Message)"
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host '未自动修改系统设置；状态不可靠时请人工核对，不要直接删除 state.json 后重启。'
    $exitCode = 1
} finally {
    if ($Action -eq 'Menu' -and $locked) {
        try { Stop-RateConsole } catch { }
        try { Stop-StreamsForControllerExit } catch { Write-RunLog 'ERROR' "退出清理失败：$($_.Exception.Message)" }
    }
    if ($locked -and $null -ne $mutex) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
}
exit $exitCode
