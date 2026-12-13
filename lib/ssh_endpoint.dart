/// SSH 连接和收藏共享同一种端点表示。主机名不区分大小写，IPv6 加方括号。
String sshAddress(String host, int port) =>
    '${host.contains(':') ? '[$host]' : host}:$port';

String sshPinKey(String host, int port) => sshAddress(host, port).toLowerCase();
