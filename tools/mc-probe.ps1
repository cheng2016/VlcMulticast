#requires -Version 5.1
param(
    [string]$Group = '239.10.10.2',
    [int]$Port = 5000,
    [string]$InterfaceIP,
    [int]$Seconds = 8
)

$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Sockets;
using System.Diagnostics;
public static class McProbe {
  public static string Run(string group, int port, string iface, int seconds) {
    var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
    s.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
    s.ReceiveBufferSize = 16 * 1024 * 1024;
    s.ReceiveTimeout = 1000;
    s.Bind(new IPEndPoint(IPAddress.Any, port));
    var g = IPAddress.Parse(group);
    var i = IPAddress.Parse(iface);
    s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership, new MulticastOption(g, i));
    long pkts = 0, bytes = 0, timeouts = 0;
    var sw = Stopwatch.StartNew();
    var buf = new byte[65535];
    while (sw.Elapsed.TotalSeconds < seconds) {
      try {
        EndPoint ep = new IPEndPoint(IPAddress.Any, 0);
        int n = s.ReceiveFrom(buf, ref ep);
        pkts++;
        bytes += n;
      } catch (SocketException ex) {
        if (ex.SocketErrorCode == SocketError.TimedOut) timeouts++;
        else throw;
      }
    }
    s.Close();
    double sec = sw.Elapsed.TotalSeconds;
    double mbps = bytes * 8.0 / sec / 1000000.0;
    return "sec=" + sec.ToString("0.0") + " pkts=" + pkts + " bytes=" + bytes +
           " mbps=" + mbps.ToString("0.00") + " timeouts=" + timeouts;
  }
}
'@

$result = [McProbe]::Run($Group, $Port, $InterfaceIP, $Seconds)
Write-Output ("iface=$InterfaceIP group=${Group}:$Port $result")
