#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Group,
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][int]$LocalPort,
    [Parameter(Mandatory = $true)][string]$InterfaceIP,
    [int]$Ttl = 1,
    [string]$LogPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($Group -notmatch '^239\.\d{1,3}\.\d{1,3}\.\d{1,3}$') { throw '组地址无效。' }
if ($Port -lt 1 -or $Port -gt 65535) { throw '端口无效。' }
if ($LocalPort -lt 1 -or $LocalPort -gt 65535) { throw '本地端口无效。' }
if ($Ttl -lt 1 -or $Ttl -gt 255) { throw 'TTL 无效。' }
$iface = [System.Net.IPAddress]::Parse($InterfaceIP)
if ([string]::IsNullOrWhiteSpace($LogPath)) { $LogPath = Join-Path $PSScriptRoot ("logs\relay-" + $LocalPort + ".log") }
$logDir = [System.IO.Path]::GetDirectoryName($LogPath)
if (-not [System.IO.Directory]::Exists($logDir)) { [void][System.IO.Directory]::CreateDirectory($logDir) }

function Write-RelayLog([string]$Level, [string]$Message) {
    $line = '{0} {1} {2}{3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level.PadRight(5), $Message, [Environment]::NewLine
    [System.IO.File]::AppendAllText($LogPath, $line, [System.Text.Encoding]::UTF8)
}

$localAddresses = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
    ForEach-Object { $_.GetIPProperties().UnicastAddresses.Address } |
    Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
    ForEach-Object { $_.ToString() }
if ($localAddresses -notcontains $InterfaceIP) {
    Write-RelayLog 'ERROR' "发送网卡 IP 不存在于本机 addresses=$($localAddresses -join ',') requested=$InterfaceIP"
    throw "发送网卡 IP 不存在于本机：$InterfaceIP"
}

try {
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;

public static class VlcUdpRelay {
    public static void Run(string group, int port, int localPort, string interfaceIP, int ttl, string logPath) {
        var rx = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
        var tx = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
        try {
            rx.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            rx.ReceiveBufferSize = 16 * 1024 * 1024;
            rx.ReceiveTimeout = 1000;
            rx.Bind(new IPEndPoint(IPAddress.Loopback, localPort));

            tx.SendBufferSize = 16 * 1024 * 1024;
            tx.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, ttl);
            tx.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface,
                IPAddress.Parse(interfaceIP).GetAddressBytes());
            Log(logPath, "INFO", "socket-ready rx=127.0.0.1:" + localPort +
                " tx=" + group + ":" + port + " iface=" + interfaceIP + " ttl=" + ttl +
                " rxBuffer=" + rx.ReceiveBufferSize + " txBuffer=" + tx.SendBufferSize);

            var remote = new IPEndPoint(IPAddress.Parse(group), port);
            var buffer = new byte[65535];
            long windowPackets = 0, windowBytes = 0, windowErrors = 0;
            long totalPackets = 0, totalBytes = 0, totalErrors = 0;
            string lastError = "";
            var windowStart = DateTime.UtcNow;
            while (true) {
                try {
                    EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                    int n = rx.ReceiveFrom(buffer, ref from);
                    windowPackets++;
                    windowBytes += n;
                    totalPackets++;
                    totalBytes += n;
                    try {
                        tx.SendTo(buffer, n, SocketFlags.None, remote);
                    } catch (SocketException ex) {
                        windowErrors++;
                        totalErrors++;
                        lastError = ex.SocketErrorCode + " " + ex.Message;
                    }
                } catch (SocketException ex) {
                    if (ex.SocketErrorCode != SocketError.TimedOut) {
                        windowErrors++;
                        totalErrors++;
                        lastError = "recv " + ex.SocketErrorCode + " " + ex.Message;
                    }
                }
                double elapsed = (DateTime.UtcNow - windowStart).TotalSeconds;
                if (elapsed >= 5) {
                    double mbps = windowBytes * 8.0 / elapsed / 1000000.0;
                    string level = (windowErrors > 0 || windowPackets == 0) ? "WARN" : "RATE";
                    Log(logPath, level, "group=" + group +
                        " window_s=" + elapsed.ToString("0.0") +
                        " pkts=" + windowPackets +
                        " bytes=" + windowBytes +
                        " mbps=" + mbps.ToString("0.00") +
                        " send_errors=" + windowErrors +
                        " total_pkts=" + totalPackets +
                        " total_mb=" + (totalBytes / 1000000.0).ToString("0.0") +
                        " total_errors=" + totalErrors +
                        " last_error=" + lastError);
                    windowPackets = 0;
                    windowBytes = 0;
                    windowErrors = 0;
                    windowStart = DateTime.UtcNow;
                }
            }
        } finally {
            rx.Dispose();
            tx.Dispose();
        }
    }

    static void Log(string path, string level, string message) {
        string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + " " + level.PadRight(5) + " " + message + Environment.NewLine;
        File.AppendAllText(path, line, Encoding.UTF8);
    }
}
"@
    Write-RelayLog 'INFO' "start pid=$PID group=$Group port=$Port local=$LocalPort iface=$InterfaceIP ttl=$Ttl"
    [VlcUdpRelay]::Run($Group, $Port, $LocalPort, $InterfaceIP, $Ttl, $LogPath)
} catch {
    Write-RelayLog 'ERROR' ("fatal: " + $_.Exception.GetType().FullName + " " + $_.Exception.Message)
    throw
}
