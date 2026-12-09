# Килл-свитч: Claude Code и десктопный Claude ходят в сеть только через VPN-туннель.
# Без параметров — фоновый сторож (запускает планировщик при входе, с правами администратора).
# С -Menu — окно с состоянием и настройками (права администратора не нужны).
# С -OpenMenu — открыть окно отдельным процессом и сразу вернуться (для /killswitch menu).
# С -StartInstall — запустить install.ps1 отдельным процессом и сразу вернуться (для /killswitch install):
#   окно UAC ждёт человека сколько угодно, а команда мода не может висеть.
# С -Status — состояние текстом (для /killswitch status).
# С -Status -Json — то же одной строкой JSON (для строки над полем ввода в Claude Code).
# С -Update — скачать последний релиз с GitHub и установить его. От администратора (задача «Claude kill-switch update»,
#   её запускает кнопка «Обновить») — ставит сам; без прав — запускает эту задачу.
# С -LoadOnly — только объявить функции (окно так загружает их в фоновый поток).
# С -RestoreProxy — вернуть прокси Windows и settings.json Claude Code, как до режима «только через прокси» (для удаления).
# С -StartDesktop — запустить десктоп с переменными прокси для его Node (задача «Claude kill-switch desktop», без админа).
param([switch]$Menu, [switch]$OpenMenu, [switch]$StartInstall, [switch]$Status, [switch]$Json, [switch]$Update, [switch]$LoadOnly,
      [switch]$RestoreProxy, [switch]$StartDesktop)

# Версия = тег релиза на GitHub без «v». Кнопка «Обновить» ставит только релизы. Плагин и /killswitch install
# берут код из ветки main — поэтому в main только готовое к выпуску
$VERSION = '0.5.1'
$GITHUB_REPO = 'mrnikitavasilenko-del/claude-vpn-killswitch'
$LATEST_RELEASE_API_URL = "https://api.github.com/repos/$GITHUB_REPO/releases/latest"
$LATEST_RELEASE_ZIP_URL = "https://github.com/$GITHUB_REPO/releases/latest/download/claude-vpn-killswitch.zip"
$UPDATE_CHECK_PERIOD_H = 24
# При входе в Windows сеть поднимается не сразу — неудачную проверку повторяем скоро, а не через сутки
$UPDATE_RETRY_PERIOD_MIN = 10
# Проверка идёт в цикле сторожа — долго ждать GitHub нельзя
$UPDATE_CHECK_TIMEOUT_S = 10
$UPDATE_DOWNLOAD_TIMEOUT_S = 60

$TASK_NAME = 'Claude kill-switch'
# Ставит обновление с правами администратора. Запустить задачу может и обычный пользователь — без окна UAC
$UPDATE_TASK_NAME = 'Claude kill-switch update'
# Запускает десктоп от пользователя без прав администратора: сторож от админа запустил бы его тоже от админа
$DESKTOP_TASK_NAME = 'Claude kill-switch desktop'
$RULE_GROUP = 'Claude kill-switch'
$POLL_PERIOD_S = 5
$MENU_REFRESH_PERIOD_MS = 5000
# Как часто окно проверяет, готов ли фоновый опрос состояния
$MENU_POLL_PERIOD_MS = 100
# Claude Code повторяет запрос до 10 раз — уведомляем о блокировке не чаще раза в минуту
$BLOCKED_TOAST_COOLDOWN_S = 60
# Событие 5157 «WFP заблокировала подключение»; %%14593 — исходящее. Пишется, если установщик включил аудит
$BLOCKED_CONNECTION_EVENT_ID = 5157
$OUTBOUND_DIRECTION = '%%14593'
# IPv4 мультикаст 224.0.0.0/4, широковещание, IPv6 мультикаст ff00::/8
$LOCAL_ONLY_DESTINATION_PATTERN = '^(22[4-9]|23\d)\.|^255\.255\.255\.255$|^ff[0-9a-f]{2}:'
# Адаптеры VPN-клиентов узнаём по описанию драйвера. Адаптер неизвестного VPN попадёт под блок:
# Claude через него работать не будет, но и мимо VPN не уйдёт
$TUNNEL_ADAPTER_DESCRIPTION_PATTERN = 'Tunnel|Wintun|WireGuard|Amnezia|TAP-Win|OpenVPN|Happ|sing-box|AnyConnect|Fortinet'
# Свои описания адаптеров, по одному в строке. Лежит в Program Files: обновление его не трогает,
# а дописать в него адаптер (то есть разрешить Claude ходить через него) может только администратор
$userTunnelDescriptionsPath = "$env:ProgramFiles\ClaudeKillSwitch\vpn-adapters.txt"

# Флаги лежат у пользователя, чтобы меню переключало их без UAC; сторож только читает их
$stateDir = Join-Path $env:LOCALAPPDATA 'ClaudeKillSwitch'
$pausedUntilRebootFlagPath = Join-Path $stateDir 'paused-until-reboot'
$autostartOffFlagPath = Join-Path $stateDir 'autostart-off'
$notificationsOffFlagPath = Join-Path $stateDir 'notifications-off'
# Режим «только через прокси»: весь Claude ходит только через локальный прокси килл-свитча, а тот — только
# через прокси-сервер пользователя. Флаг лишь добавляет блокировку — ему место без UAC
$proxyOnlyFlagPath = Join-Path $stateDir 'proxy-only'
# «Без VPN не выпускать» включено по умолчанию: флаг означает, что выключено (локальный прокси идёт к серверу и без VPN)
$requireVpnOffFlagPath = Join-Path $stateDir 'require-vpn-off'
# Адрес прокси-сервера пользователя (с логином и паролем) и необязательный SHA-256 его сертификата
$upstreamConfigPath = Join-Path $stateDir 'upstream.txt'
# Пишет сторож: работает ли локальный прокси, IP выхода, удалось ли настроить Windows и Claude Code
$proxyStatePath = Join-Path $stateDir 'proxy-state.json'
# Что стояло до включения режима — вернуть при выключении
$systemProxyBackupPath = Join-Path $stateDir 'system-proxy-backup.json'
$claudeEnvBackupPath = Join-Path $stateDir 'claude-env-backup.txt'
$claudeSettingsPath = "$env:USERPROFILE\.claude\settings.json"
$FORWARDER_PORT = 47128
$FORWARDER_URL = "http://127.0.0.1:$FORWARDER_PORT"
$PAC_URL = "$FORWARDER_URL/proxy.pac"
$CLAUDE_ENV_PROXY_NAMES = 'HTTPS_PROXY', 'HTTP_PROXY', 'NO_PROXY'
# Корпоративные настройки десктопа; писать сюда может только администратор (сторож)
$DESKTOP_POLICY_KEY = 'HKCU:\SOFTWARE\Policies\Claude'
$DESKTOP_UPDATE_EXE_PATH = "$env:LOCALAPPDATA\AnthropicClaude\Update.exe"
# Exe десктопа (Squirrel) в журнале блокировок: \device\...\anthropicclaude\app-<версия>\claude.exe
$DESKTOP_EXE_IN_AUDIT_PATTERN = '\\anthropicclaude\\app-[^\\]+\\claude\.exe$'
$EXIT_CHECK_PERIOD_MIN = 5
# Сторож пишет состояние каждые 5 с — старше 30 с значит, что сторож (и локальный прокси) не работает
$PROXY_STATE_STALE_S = 30
# Сайты, которые десктоп открывает сам (найдены в его app.asar). Сторонние (Sentry, Datadog, Stripe, Intercom)
# сюда не входят: иначе через прокси пошли бы и браузеры на любых сайтах с ними — в этом режиме они у десктопа не грузятся
$CLAUDE_PROXY_DOMAINS = 'claude.ai', 'claude.com', 'anthropic.com', 'claudeusercontent.com'
# Флаги INTERNET_PER_CONN_FLAGS: напрямую, ручной прокси, PAC
$PROXY_TYPE_DIRECT = 1
$PROXY_TYPE_PROXY = 2
$PROXY_TYPE_AUTO_PROXY_URL = 4
$PROXY_TYPE_AUTO_DETECT = 8
# Claude в этом режиме может только на loopback: всё остальное IPv4 и IPv6 закрыто правилом
$NON_LOOPBACK_ADDRESSES = '0.0.0.0-126.255.255.255', '128.0.0.0-255.255.255.255', '::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff'
# Внутри — номер новой версии; пишет сторож, читают окно и /killswitch status
$availableUpdateFlagPath = Join-Path $stateDir 'update-available'

# PowerShell 5.1 по умолчанию не включает TLS 1.2, а GitHub без него не отвечает
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# -EvenIfMuted — для ответа на действие человека (кнопка «Обновить»): его он ждёт и при выключенных уведомлениях
function Show-Toast($title, $body, [switch]$EvenIfMuted) {
    if ((Test-Path $notificationsOffFlagPath) -and -not $EvenIfMuted) { return }
    [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
    [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
    $toastXml = [Windows.Data.Xml.Dom.XmlDocument]::new()
    # В тексте бывают ответы прокси и адреса — экранируем, чтобы «<» или «&» не ломали XML уведомления
    $toastXml.LoadXml("<toast><visual><binding template=`"ToastGeneric`"><text>$([Security.SecurityElement]::Escape($title))</text>" +
        "<text>$([Security.SecurityElement]::Escape($body))</text></binding></visual></toast>")
    $powershellAppId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($powershellAppId).Show([Windows.UI.Notifications.ToastNotification]::new($toastXml))
}

# Сравнивает свою версию с последним релизом на GitHub. Новее — флаг и уведомление (одно на каждую версию).
# Возвращает, удалось ли узнать версию
function Update-AvailableUpdateFlag {
    try {
        $latestRelease = Invoke-RestMethod $LATEST_RELEASE_API_URL -TimeoutSec $UPDATE_CHECK_TIMEOUT_S
    } catch {
        return $false
    }
    $latestVersion = "$($latestRelease.tag_name)".TrimStart('v')
    if ($latestVersion -notmatch '^\d+(\.\d+)+$') { return $false }
    if ([version]$latestVersion -le [version]$VERSION) {
        Remove-Item $availableUpdateFlagPath -ErrorAction SilentlyContinue
        return $true
    }
    $isAlreadyNotified = (Get-Content $availableUpdateFlagPath -ErrorAction SilentlyContinue) -eq $latestVersion
    if (-not $isAlreadyNotified) {
        Set-Content $availableUpdateFlagPath $latestVersion
        Show-Toast 'Доступно обновление Claude kill-switch' "Версия $latestVersion. Обновить можно в окне Claude kill-switch."
    }
    $true
}

# exe в папке и подпапках. Папки нет — пусто: PowerShell 5.1 с -Recurse на несуществующем пути ищет её имя
# по всему родителю (весь %LOCALAPPDATA% — 40 с на каждом цикле сторожа)
function Get-ExePathsUnder($rootPath, $depth) {
    if (-not (Test-Path -LiteralPath $rootPath -PathType Container)) { return }
    (Get-ChildItem -LiteralPath $rootPath -Recurse -Depth $depth -Filter *.exe -ErrorAction SilentlyContinue).FullName
}

function Get-ClaudeExePaths {
    $cliExePaths = @("$env:USERPROFILE\.local\bin\claude.exe") +
        @((Get-ChildItem "$env:USERPROFILE\.local\share\claude\versions" -File -ErrorAction SilentlyContinue).FullName)
    # Десктоп ставит каждую версию в свою папку app-<версия>, поэтому список пересобирается каждый цикл.
    # Глубина 6 — чтобы достать и вспомогательные exe в resources\app.asar.unpacked
    $desktopExePaths = @(Get-ExePathsUnder "$env:LOCALAPPDATA\AnthropicClaude" 6)
    # Встроенный в десктоп Claude Code (вкладка Code): %APPDATA%\Claude\claude-code\<версия>\<хэш>\claude.exe
    $desktopCodeExePaths = @(Get-ExePathsUnder "$env:APPDATA\Claude\claude-code" 3)
    # Десктоп, установленный как MSIX (Microsoft Store, корпоративная раскатка)
    # Глубина 6 — github-mcp-server.exe лежит в app\resources\app.asar.unpacked\resources\github-mcp
    $storeExePaths = @(Get-AppxPackage -Name '*Claude*' -ErrorAction SilentlyContinue | ForEach-Object {
        Get-ExePathsUnder $_.InstallLocation 6
        # MSIX пишет %APPDATA% в свой LocalCache\Roaming: там лежат native host и claude.exe вкладки Code
        Get-ExePathsUnder "$env:LOCALAPPDATA\Packages\$($_.PackageFamilyName)\LocalCache\Roaming" 4 })
    # Вкладка Code у десктопа из Store: %LOCALAPPDATA%\Claude-Data\claude_<издатель>\claude-code\<версия>\<хэш>\claude.exe
    $storeCodeExePaths = @(Get-ExePathsUnder "$env:LOCALAPPDATA\Claude-Data" 5)
    @($cliExePaths + $desktopExePaths + $desktopCodeExePaths + $storeExePaths + $storeCodeExePaths | Where-Object { $_ -and (Test-Path $_) } | Sort-Object)
}

# Локальный прокси режима «только через прокси» и всё, что ему нужно от Windows. C# — потому что PowerShell
# не умеет держать сотни соединений в фоне. Компилируется при первом использовании (Initialize-ProxyType).
# Логин и пароль прокси живут только в поле authorization: ни в свойства, ни в тексты ошибок они не попадают
$PROXY_CSHARP = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

// Слушает 127.0.0.1: CONNECT, http:// и https:// без CONNECT (Claude Code, десктоп) ведёт туннелем
// через прокси пользователя, по /proxy.pac отдаёт PAC для настроек прокси Windows
public class KsProxy {
    const int TimeoutMs = 15000;
    static readonly Encoding Latin1 = Encoding.GetEncoding(28591);
    readonly string upstreamHost;
    readonly int upstreamPort;
    readonly bool isUpstreamTls;
    readonly string authorization;
    readonly string pin;
    readonly int listenPort;
    readonly string pac;
    TcpListener listener;
    volatile bool isRunning;
    volatile bool isChecking;
    volatile bool isBlocked;
    // Открытые туннели — чтобы оборвать их, когда пропал VPN
    readonly HashSet<IDisposable> tunnels = new HashSet<IDisposable>();
    public volatile string ExitIp;
    public volatile string CheckError;
    public DateTime CheckedAt;

    public KsProxy(string upstreamUrl, string certificatePin, int port, string pacScript) {
        Uri uri;
        if (!Uri.TryCreate((upstreamUrl ?? "").Trim(), UriKind.Absolute, out uri) || (uri.Scheme != "https" && uri.Scheme != "http"))
            throw new ArgumentException("Адрес прокси должен быть вида https://логин:пароль@сервер:порт");
        upstreamHost = uri.DnsSafeHost;
        upstreamPort = uri.Port;
        isUpstreamTls = uri.Scheme == "https";
        if (uri.UserInfo.Length > 0) {
            int colon = uri.UserInfo.IndexOf(':');
            string user = colon < 0 ? uri.UserInfo : uri.UserInfo.Substring(0, colon);
            string password = colon < 0 ? "" : uri.UserInfo.Substring(colon + 1);
            authorization = "Basic " + Convert.ToBase64String(Encoding.UTF8.GetBytes(
                Uri.UnescapeDataString(user) + ":" + Uri.UnescapeDataString(password)));
        }
        pin = (certificatePin ?? "").Replace(":", "").Replace(" ", "").Trim().ToLowerInvariant();
        if (pin.Length > 0 && (pin.Length != 64 || !IsHex(pin)))
            throw new ArgumentException("SHA-256 сертификата — 64 шестнадцатеричных символа");
        listenPort = port;
        pac = pacScript ?? "";
    }

    public string HostPort { get { return (upstreamHost.Contains(":") ? "[" + upstreamHost + "]" : upstreamHost) + ":" + upstreamPort; } }
    public bool IsRunning { get { return isRunning; } }

    // «Без VPN не выпускать»: пока VPN нет, к прокси-серверу не подключаемся и рвём открытые туннели.
    // Сам прокси работает в powershell.exe, которого брандмауэр не держит, — эта проверка единственная защита
    public bool IsBlocked {
        get { return isBlocked; }
        set {
            isBlocked = value;
            if (value) CloseTunnels();
        }
    }

    // Индексы подключённых VPN-адаптеров, пока VPN обязателен (null — не обязателен). Сторож проверяет VPN раз в 5 с,
    // а смену адресов Windows сообщает сразу: пропал адаптер VPN — блокируем, не дожидаясь сторожа
    public volatile int[] VpnInterfaceIndexes;

    public void Start() {
        listener = new TcpListener(IPAddress.Loopback, listenPort);
        // Порт не делим с другой программой: иначе она могла бы принимать соединения Claude вместо нас
        listener.ExclusiveAddressUse = true;
        listener.Start();
        isRunning = true;
        NetworkChange.NetworkAddressChanged += OnNetworkAddressChanged;
        Task.Run(() => AcceptLoop());
    }

    public void Stop() {
        isRunning = false;
        NetworkChange.NetworkAddressChanged -= OnNetworkAddressChanged;
        try { if (listener != null) listener.Stop(); } catch { }
        CloseTunnels();
    }

    void CloseTunnels() {
        lock (tunnels) {
            foreach (IDisposable tunnel in tunnels) {
                // Клиенту — сброс (RST), а не FIN: FIN ждал бы, пока клиент дочитает уже принятые данные
                TcpClient socketOwner = tunnel as TcpClient;
                try { if (socketOwner != null) socketOwner.Client.Close(0); } catch { }
                try { tunnel.Dispose(); } catch { }
            }
            tunnels.Clear();
        }
    }

    void OnNetworkAddressChanged(object sender, EventArgs e) {
        int[] vpnIndexes = VpnInterfaceIndexes;
        if (vpnIndexes == null) return;
        try {
            foreach (NetworkInterface adapter in NetworkInterface.GetAllNetworkInterfaces()) {
                if (adapter.OperationalStatus != OperationalStatus.Up) continue;
                IPv4InterfaceProperties ipv4 = null;
                try { ipv4 = adapter.GetIPProperties().GetIPv4Properties(); } catch { }
                if (ipv4 != null && Array.IndexOf(vpnIndexes, ipv4.Index) >= 0) return;
            }
        } catch { }
        IsBlocked = true;
    }

    // Проверка выхода в фоне: результат — в ExitIp / CheckError / CheckedAt
    public void StartExitCheck() {
        if (isChecking) return;
        isChecking = true;
        Task.Run(async () => {
            try { ExitIp = await CheckExitAsync(); CheckError = null; }
            catch (Exception e) { ExitIp = null; CheckError = e.GetBaseException().Message; }
            finally { CheckedAt = DateTime.Now; isChecking = false; }
        });
    }

    // То же синхронно — для кнопки «Проверить». Task.Run: без контекста окна await не зависнет
    public string CheckExit() {
        try { return Task.Run(() => CheckExitAsync()).GetAwaiter().GetResult(); }
        catch (Exception e) { throw new IOException(e.GetBaseException().Message); }
    }

    async Task AcceptLoop() {
        try {
            while (true) {
                TcpClient client = await listener.AcceptTcpClientAsync();
                Task handling = HandleClient(client);
            }
        } catch { } finally { isRunning = false; }
    }

    async Task HandleClient(TcpClient client) {
        Stream upstream = null;
        try {
            client.NoDelay = true;
            NetworkStream clientStream = client.GetStream();
            // Молчащий клиент не держит соединение вечно
            string head = await WithTimeout(ReadHead(clientStream));
            string[] lines = head.Split(new[] { "\r\n" }, StringSplitOptions.RemoveEmptyEntries);
            string[] requestLine = lines[0].Split(' ');
            if (requestLine.Length < 3) return;
            string method = requestLine[0], target = requestLine[1];
            if (method == "GET" && target.StartsWith("/proxy.pac")) {
                byte[] body = Encoding.UTF8.GetBytes(pac);
                await WriteText(clientStream, "HTTP/1.1 200 OK\r\nContent-Type: application/x-ns-proxy-autoconfig\r\nCache-Control: no-cache\r\n" +
                    "Content-Length: " + body.Length + "\r\nConnection: close\r\n\r\n");
                await clientStream.WriteAsync(body, 0, body.Length);
                return;
            }
            if (isBlocked) {
                await WriteText(clientStream, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return;
            }
            string hostPort;
            byte[] firstRequest = null;
            // Задан — к серверу TLS ставим мы сами (https-запрос пришёл без CONNECT)
            string originTlsHost = null;
            if (method == "CONNECT") {
                hostPort = target;
            } else if (target.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) {
                // Обычный HTTP: тот же запрос прокси-серверу (CONNECT на порт 80 прокси часто запрещают), со своим логином
                hostPort = null;
                firstRequest = BuildForwardedRequest(lines[0], lines, authorization == null ? null : "Proxy-Authorization: " + authorization);
            } else if (target.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) {
                // axios (мост сессий Code в десктопе) шлёт https через http-прокси без CONNECT — адрес целиком в строке запроса.
                // Раньше отвечали 400 и закрывали, не дочитав тело, — клиент видел ECONNRESET. Теперь: туннель к серверу,
                // TLS с проверкой сертификата, запрос в обычной форме. Логин прокси серверу не отдаём
                Uri originUri = new Uri(target);
                hostPort = originUri.Host + ":" + originUri.Port;
                originTlsHost = originUri.IdnHost;
                firstRequest = BuildForwardedRequest(method + " " + originUri.PathAndQuery + " " + requestLine[2], lines, null);
            } else {
                await WriteText(clientStream, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return;
            }
            // В C# 5 (его компилирует PowerShell 5.1) нельзя await внутри catch
            try {
                upstream = await OpenTunnel(hostPort);
                if (originTlsHost != null) {
                    SslStream originTls = new SslStream(upstream, false);
                    await WithTimeout(originTls.AuthenticateAsClientAsync(originTlsHost, null, SslProtocols.Tls12, true));
                    upstream = originTls;
                }
            } catch {
                if (upstream != null) upstream.Dispose();
                upstream = null;
            }
            if (upstream == null) {
                await WriteText(clientStream, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return;
            }
            lock (tunnels) { tunnels.Add(upstream); tunnels.Add(client); }
            // VPN мог пропасть, пока открывался туннель
            if (isBlocked) return;
            if (firstRequest == null) await WriteText(clientStream, "HTTP/1.1 200 Connection Established\r\n\r\n");
            else await upstream.WriteAsync(firstRequest, 0, firstRequest.Length);
            Task toUpstream = clientStream.CopyToAsync(upstream), toClient = upstream.CopyToAsync(clientStream);
            // Клиент закончил отправку (полузакрыл соединение) — ответ сервера всё равно дочитываем
            if (await Task.WhenAny(toUpstream, toClient) == toUpstream && toUpstream.Status == TaskStatus.RanToCompletion) await toClient;
        } catch {
        } finally {
            if (upstream != null) {
                lock (tunnels) { tunnels.Remove(upstream); tunnels.Remove(client); }
                upstream.Dispose();
            }
            client.Close();
        }
    }

    // Туннель через прокси пользователя: TCP, TLS (если https), CONNECT с логином. Ждём «200», иначе ошибка.
    // hostPort = null — только соединение с прокси, для обычного HTTP-запроса
    async Task<Stream> OpenTunnel(string hostPort) {
        if (isBlocked) throw new IOException("VPN не подключён");
        TcpClient tcp = new TcpClient();
        Stream stream = null;
        try {
            tcp.NoDelay = true;
            await WithTimeout(tcp.ConnectAsync(upstreamHost, upstreamPort));
            stream = tcp.GetStream();
            if (isUpstreamTls) {
                SslStream tls = new SslStream(stream, false, ValidateUpstreamCertificate);
                stream = tls;
                await WithTimeout(tls.AuthenticateAsClientAsync(upstreamHost, null, SslProtocols.Tls12, false));
            }
            if (hostPort == null) return stream;
            await WriteText(stream, "CONNECT " + hostPort + " HTTP/1.1\r\nHost: " + hostPort + "\r\n" +
                (authorization == null ? "" : "Proxy-Authorization: " + authorization + "\r\n") + "\r\n");
            string[] status = (await WithTimeout(ReadHead(stream))).Split(' ');
            string code = status.Length > 1 ? status[1] : "?";
            if (code != "200")
                throw new IOException("Прокси ответил " + code + (code == "407" || code == "401" ? ": неверный логин или пароль" : ""));
            return stream;
        } catch {
            if (stream != null) stream.Dispose();
            tcp.Close();
            throw;
        }
    }

    // Без отпечатка — обычная проверка Windows; с отпечатком — SHA-256 только сертификата самого сервера.
    // Цепочку присылает сервер: подменивший его вложил бы туда настоящий сертификат и получил бы пароль
    bool ValidateUpstreamCertificate(object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors errors) {
        if (pin.Length == 0) return errors == SslPolicyErrors.None;
        return certificate != null && Sha256Hex(certificate.GetRawCertData()) == pin;
    }

    // IP выхода: через туннель к api.ipify.org, TLS до него с обычной проверкой сертификата
    async Task<string> CheckExitAsync() {
        using (Stream tunnel = await OpenTunnel("api.ipify.org:443"))
        using (SslStream tls = new SslStream(tunnel, false)) {
            await WithTimeout(tls.AuthenticateAsClientAsync("api.ipify.org", null, SslProtocols.Tls12, true));
            await WriteText(tls, "GET / HTTP/1.0\r\nHost: api.ipify.org\r\nUser-Agent: claude-killswitch\r\n\r\n");
            MemoryStream response = new MemoryStream();
            await WithTimeout(tls.CopyToAsync(response));
            string text = Latin1.GetString(response.ToArray());
            int bodyStart = text.IndexOf("\r\n\r\n");
            IPAddress exitIp;
            if (text.Split(' ').Length < 2 || text.Split(' ')[1] != "200" || bodyStart < 0 ||
                !IPAddress.TryParse(text.Substring(bodyStart + 4).Trim(), out exitIp))
                throw new IOException("api.ipify.org не вернул IP");
            return exitIp.ToString();
        }
    }

    // Запрос дальше по цепочке: без заголовков клиент↔прокси и с Connection: close — следующий запрос
    // на этом соединении может быть к другому хосту
    static byte[] BuildForwardedRequest(string firstLine, string[] lines, string extraHeader) {
        StringBuilder request = new StringBuilder(firstLine + "\r\n");
        for (int i = 1; i < lines.Length; i++) {
            string name = lines[i].Split(':')[0].Trim().ToLowerInvariant();
            if (name != "proxy-connection" && name != "connection" && name != "keep-alive" && name != "proxy-authorization")
                request.Append(lines[i]).Append("\r\n");
        }
        if (extraHeader != null) request.Append(extraHeader + "\r\n");
        request.Append("Connection: close\r\n\r\n");
        return Latin1.GetBytes(request.ToString());
    }

    static async Task<string> ReadHead(Stream stream) {
        List<byte> head = new List<byte>();
        byte[] oneByte = new byte[1];
        while (true) {
            if (await stream.ReadAsync(oneByte, 0, 1) == 0) throw new IOException("Соединение закрыто");
            head.Add(oneByte[0]);
            int n = head.Count;
            if (n >= 4 && head[n - 4] == 13 && head[n - 3] == 10 && head[n - 2] == 13 && head[n - 1] == 10)
                return Latin1.GetString(head.ToArray());
            if (n > 65536) throw new IOException("Слишком длинный заголовок");
        }
    }

    static Task WriteText(Stream stream, string text) {
        byte[] bytes = Latin1.GetBytes(text);
        return stream.WriteAsync(bytes, 0, bytes.Length);
    }

    static async Task WithTimeout(Task task) {
        if (await Task.WhenAny(task, Task.Delay(TimeoutMs)) != task) throw new TimeoutException("Прокси не отвечает");
        await task;
    }

    static async Task<T> WithTimeout<T>(Task<T> task) {
        if (await Task.WhenAny(task, Task.Delay(TimeoutMs)) != task) throw new TimeoutException("Прокси не отвечает");
        return await task;
    }

    static bool IsHex(string text) {
        foreach (char c in text) if (!Uri.IsHexDigit(c)) return false;
        return true;
    }

    static string Sha256Hex(byte[] data) {
        using (SHA256 sha = SHA256.Create()) return BitConverter.ToString(sha.ComputeHash(data)).Replace("-", "").ToLowerInvariant();
    }

    // Прокси Windows текущего пользователя (его читают WinINET и Chromium/Electron): флаги, сервер, исключения, PAC.
    // Через INTERNET_OPTION_PER_CONNECTION_OPTION — так Windows сама обновляет и реестр, и запущенные программы
    [DllImport("wininet.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool InternetQueryOption(IntPtr handle, int option, IntPtr buffer, ref int length);
    [DllImport("wininet.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool InternetSetOption(IntPtr handle, int option, IntPtr buffer, int length);
    [DllImport("kernel32.dll")]
    static extern IntPtr GlobalFree(IntPtr memory);
    const int PerConnectionOption = 75, SettingsChanged = 39, Refresh = 37;
    // PER_CONN_FLAGS, PER_CONN_PROXY_SERVER, PER_CONN_PROXY_BYPASS, PER_CONN_AUTOCONFIG_URL
    const int OptionCount = 4;

    public static Hashtable GetSystemProxy() {
        IntPtr options = AllocateOptions(), list = AllocateList(options);
        try {
            int listSize = ListSize;
            if (!InternetQueryOption(IntPtr.Zero, PerConnectionOption, list, ref listSize)) throw new System.ComponentModel.Win32Exception();
            Hashtable settings = new Hashtable();
            settings["Flags"] = Marshal.ReadInt32(options, ValueOffset);
            settings["Server"] = TakeString(options, 1);
            settings["Bypass"] = TakeString(options, 2);
            settings["AutoConfigUrl"] = TakeString(options, 3);
            return settings;
        } finally {
            Marshal.FreeHGlobal(list);
            Marshal.FreeHGlobal(options);
        }
    }

    public static void SetSystemProxy(int flags, string server, string bypass, string autoConfigUrl) {
        IntPtr options = AllocateOptions(), list = AllocateList(options);
        string[] values = { server, bypass, autoConfigUrl };
        try {
            Marshal.WriteInt32(options, ValueOffset, flags);
            for (int i = 0; i < values.Length; i++)
                Marshal.WriteIntPtr(options, (i + 1) * OptionSize + ValueOffset, values[i] == null ? IntPtr.Zero : Marshal.StringToHGlobalUni(values[i]));
            if (!InternetSetOption(IntPtr.Zero, PerConnectionOption, list, ListSize)) throw new System.ComponentModel.Win32Exception();
            InternetSetOption(IntPtr.Zero, SettingsChanged, IntPtr.Zero, 0);
            InternetSetOption(IntPtr.Zero, Refresh, IntPtr.Zero, 0);
        } finally {
            for (int i = 0; i < values.Length; i++) {
                IntPtr text = Marshal.ReadIntPtr(options, (i + 1) * OptionSize + ValueOffset);
                if (text != IntPtr.Zero) Marshal.FreeHGlobal(text);
            }
            Marshal.FreeHGlobal(list);
            Marshal.FreeHGlobal(options);
        }
    }

    // INTERNET_PER_CONN_OPTION: DWORD + union (8 байт, на x64 с выравниванием до 8)
    static int OptionSize { get { return IntPtr.Size == 8 ? 16 : 12; } }
    static int ValueOffset { get { return IntPtr.Size == 8 ? 8 : 4; } }
    // INTERNET_PER_CONN_OPTION_LIST: DWORD, LPWSTR, DWORD, DWORD, указатель
    static int ListSize { get { return IntPtr.Size == 8 ? 32 : 20; } }

    static IntPtr AllocateOptions() {
        IntPtr options = Marshal.AllocHGlobal(OptionSize * OptionCount);
        for (int i = 0; i < OptionSize * OptionCount; i++) Marshal.WriteByte(options, i, 0);
        for (int i = 0; i < OptionCount; i++) Marshal.WriteInt32(options, i * OptionSize, i + 1);
        return options;
    }

    static IntPtr AllocateList(IntPtr options) {
        int p = IntPtr.Size;
        IntPtr list = Marshal.AllocHGlobal(ListSize);
        Marshal.WriteInt32(list, 0, ListSize);
        Marshal.WriteIntPtr(list, p, IntPtr.Zero);
        Marshal.WriteInt32(list, 2 * p, OptionCount);
        Marshal.WriteInt32(list, 2 * p + 4, 0);
        Marshal.WriteIntPtr(list, 2 * p + 8, options);
        return list;
    }

    static string TakeString(IntPtr options, int index) {
        IntPtr text = Marshal.ReadIntPtr(options, index * OptionSize + ValueOffset);
        if (text == IntPtr.Zero) return null;
        string value = Marshal.PtrToStringUni(text);
        GlobalFree(text);
        return value;
    }

    // Чтение и правка env в settings.json Claude Code: остальные ключи и их порядок сохраняются,
    // отступ — два пробела. ConvertTo-Json из PowerShell 5.1 для этого не годится: режет глубину и коверкает отступы
    public static string[] GetEnv(string json, string[] names) {
        Dictionary<string, object> env = GetEnvObject(ParseObject(json), false);
        string[] values = new string[names.Length];
        for (int i = 0; i < names.Length; i++) {
            object value;
            if (env != null && env.TryGetValue(names[i], out value) && value != null) values[i] = Convert.ToString(value, CultureInfo.InvariantCulture);
        }
        return values;
    }

    // Пустое значение — убрать ключ (PowerShell передаёт $null в string[] пустой строкой)
    public static string SetEnv(string json, string[] names, string[] values) {
        Dictionary<string, object> root = ParseObject(json);
        Dictionary<string, object> env = GetEnvObject(root, true);
        for (int i = 0; i < names.Length; i++) {
            string value = i < values.Length ? values[i] : null;
            if (string.IsNullOrEmpty(value)) env.Remove(names[i]);
            else env[names[i]] = value;
        }
        StringBuilder text = new StringBuilder();
        WriteJson(text, root, 0);
        return text.Append('\n').ToString();
    }

    static Dictionary<string, object> ParseObject(string json) {
        if (string.IsNullOrWhiteSpace(json)) return new Dictionary<string, object>();
        Dictionary<string, object> root = new JavaScriptSerializer().DeserializeObject(json) as Dictionary<string, object>;
        if (root == null) throw new FormatException("settings.json: ожидался объект");
        return root;
    }

    static Dictionary<string, object> GetEnvObject(Dictionary<string, object> root, bool create) {
        object env;
        if (root.TryGetValue("env", out env) && env is Dictionary<string, object>) return (Dictionary<string, object>)env;
        if (env != null) throw new FormatException("settings.json: env — не объект");
        if (!create) return null;
        Dictionary<string, object> newEnv = new Dictionary<string, object>();
        root["env"] = newEnv;
        return newEnv;
    }

    static void WriteJson(StringBuilder text, object value, int depth) {
        if (value == null) { text.Append("null"); return; }
        if (value is string) { WriteJsonString(text, (string)value); return; }
        if (value is bool) { text.Append((bool)value ? "true" : "false"); return; }
        IDictionary<string, object> map = value as IDictionary<string, object>;
        if (map != null) {
            if (map.Count == 0) { text.Append("{}"); return; }
            text.Append("{\n");
            int i = 0;
            foreach (KeyValuePair<string, object> item in map) {
                text.Append(' ', (depth + 1) * 2);
                WriteJsonString(text, item.Key);
                text.Append(": ");
                WriteJson(text, item.Value, depth + 1);
                text.Append(++i < map.Count ? ",\n" : "\n");
            }
            text.Append(' ', depth * 2).Append('}');
            return;
        }
        IList list = value as IList;
        if (list != null) {
            if (list.Count == 0) { text.Append("[]"); return; }
            text.Append("[\n");
            for (int i = 0; i < list.Count; i++) {
                text.Append(' ', (depth + 1) * 2);
                WriteJson(text, list[i], depth + 1);
                text.Append(i + 1 < list.Count ? ",\n" : "\n");
            }
            text.Append(' ', depth * 2).Append(']');
            return;
        }
        if (value is double) { text.Append(((double)value).ToString("R", CultureInfo.InvariantCulture)); return; }
        text.Append(Convert.ToString(value, CultureInfo.InvariantCulture));
    }

    static void WriteJsonString(StringBuilder text, string value) {
        text.Append('"');
        foreach (char c in value) {
            if (c == '"') text.Append("\\\"");
            else if (c == '\\') text.Append("\\\\");
            else if (c == '\n') text.Append("\\n");
            else if (c == '\r') text.Append("\\r");
            else if (c == '\t') text.Append("\\t");
            else if (c < ' ') text.Append("\\u").Append(((int)c).ToString("x4"));
            else text.Append(c);
        }
        text.Append('"');
    }
}
'@

function Initialize-ProxyType {
    if (-not ('KsProxy' -as [type])) {
        Add-Type -TypeDefinition $PROXY_CSHARP -ReferencedAssemblies System.Web.Extensions
    }
}

# Свой прокси пользователя: upstream.txt со строками url=… и pin=…. Наружу отдаём только «сервер:порт» —
# адрес целиком (с логином и паролем) нужен лишь локальному прокси
function Get-UpstreamConfig {
    $config = @{}
    foreach ($line in @(Get-Content $upstreamConfigPath -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ($line -match '^\s*(url|pin)\s*=\s*(.*?)\s*$') { $config[$Matches[1]] = $Matches[2] }
    }
    if (-not $config.url) { return $null }
    $upstreamUri = $null
    if (-not [Uri]::TryCreate($config.url, 'Absolute', [ref]$upstreamUri)) { return $null }
    @{ Url = $config.url; Pin = "$($config.pin)"; HostPort = "$($upstreamUri.Host):$($upstreamUri.Port)" }
}

# Файл с паролем — только пользователю, администраторам и SYSTEM
function Save-UpstreamConfig($url, $pin) {
    New-Item -ItemType Directory -Force $stateDir | Out-Null
    Set-Content $upstreamConfigPath -Encoding UTF8 -Value @("url=$url", "pin=$pin")
    $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    icacls $upstreamConfigPath /inheritance:r /grant:r "*${userSid}:F" '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
}

# Для кнопки «Проверить»: IP выхода через этот прокси или текст ошибки (без логина и пароля)
function Test-Upstream($url, $pin) {
    # «Без VPN не выпускать» касается и проверки: она тоже несёт логин и пароль к прокси
    $isVpnRequired = -not (Test-Path $requireVpnOffFlagPath)
    if ($isVpnRequired -and -not (Get-TunnelAdapters | Where-Object { Test-TunnelConnected $_ })) {
        return @{ Error = 'VPN не подключён, а «Без VPN не выпускать» включено.' }
    }
    try {
        Initialize-ProxyType
        @{ ExitIp = [KsProxy]::new($url, $pin, 0, '').CheckExit() }
    } catch {
        @{ Error = $_.Exception.GetBaseException().Message }
    }
}

# PAC для прокси Windows: сайты Claude — через локальный прокси, остальное напрямую (браузеров не касается)
function Get-ProxyPac {
    $domainList = ($CLAUDE_PROXY_DOMAINS | ForEach-Object { "'$_'" }) -join ', '
    "function FindProxyForURL(url, host) {`n  host = host.toLowerCase();`n  var domains = [$domainList];`n" +
    "  for (var i = 0; i < domains.length; i++) {`n    if (host == domains[i] || dnsDomainIs(host, '.' + domains[i])) return 'PROXY 127.0.0.1:$FORWARDER_PORT';`n  }`n" +
    "  return 'DIRECT';`n}`n"
}

# Состояние режима, которое пишет сторож (окно и /killswitch status сами локальный прокси не видят)
function Get-ProxyModeState {
    try { $proxyState = Get-Content $proxyStatePath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } catch { return $null }
    $isFresh = ((Get-Date) - [datetime]$proxyState.updatedAt).TotalSeconds -lt $PROXY_STATE_STALE_S
    @{ IsFresh = $isFresh; Forwarder = $(if ($isFresh) { $proxyState.forwarder } else { 'stopped' }); ExitIp = $proxyState.exitIp
       CheckError = $proxyState.checkError; SystemProxy = $proxyState.systemProxy; ClaudeSettings = $proxyState.claudeSettings
       LastExitIp = $proxyState.lastExitIp }
}

# Встроенный список плюс описания из vpn-adapters.txt. Свои описания — как текст (скобки не ломают) и только целиком:
# слишком общее слово («Adapter», «Intel») иначе объявило бы туннелем физический адаптер
function Get-TunnelAdapterPattern {
    $userDescriptions = @(Get-Content $userTunnelDescriptionsPath -Encoding UTF8 -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object { "^$([regex]::Escape($_))$" })
    (@($TUNNEL_ADAPTER_DESCRIPTION_PATTERN) + $userDescriptions) -join '|'
}

function Get-TunnelAdapters {
    $tunnelPattern = Get-TunnelAdapterPattern
    @(Get-NetAdapter | Where-Object InterfaceDescription -match $tunnelPattern)
}

# Адаптер VPN может остаться Up после отключения — подключённым считаем, только если через него идёт интернет
# (маршрут по умолчанию или пара /1, как у OpenVPN)
function Test-TunnelConnected($tunnelAdapter) {
    $tunnelAdapter.Status -eq 'Up' -and [bool](Get-NetRoute -InterfaceIndex $tunnelAdapter.ifIndex -ErrorAction SilentlyContinue `
        -DestinationPrefix '0.0.0.0/0', '0.0.0.0/1', '128.0.0.0/1', '::/0')
}

# Считаем по реестру: Get-NetFirewallRule без прав администратора правил не видит, а вывод netsh зависит от языка Windows
function Get-ActiveRuleCount {
    $firewallRulesKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules'
    $ruleGroupMarker = "|EmbedCtxt=$RULE_GROUP|"
    @((Get-ItemProperty $firewallRulesKey -ErrorAction SilentlyContinue).PSObject.Properties | Where-Object {
        $_.Value -is [string] -and $_.Value.Contains($ruleGroupMarker) -and $_.Value.Contains('|Active=TRUE|') }).Count
}

# Всё, что показывают меню и /killswitch status, — без прав администратора
function Get-KillSwitchState {
    $tunnelAdapters = Get-TunnelAdapters
    $watcherTask = Get-ScheduledTask -TaskName $TASK_NAME -ErrorAction SilentlyContinue
    @{
        TunnelAdapters = $tunnelAdapters
        ConnectedTunnel = $tunnelAdapters | Where-Object { Test-TunnelConnected $_ } | Select-Object -First 1
        IsInstalled = [bool]$watcherTask
        IsWatcherRunning = $watcherTask.State -eq 'Running'
        IsPausedUntilReboot = Test-Path $pausedUntilRebootFlagPath
        IsAutostartOff = Test-Path $autostartOffFlagPath
        IsNotificationsOff = Test-Path $notificationsOffFlagPath
        IsProxyOnly = Test-Path $proxyOnlyFlagPath
        IsVpnRequired = -not (Test-Path $requireVpnOffFlagPath)
        UpstreamHostPort = (Get-UpstreamConfig).HostPort
        ProxyMode = Get-ProxyModeState
        AvailableUpdateVersion = Get-Content $availableUpdateFlagPath -ErrorAction SilentlyContinue
        ActiveRuleCount = Get-ActiveRuleCount
        IsNpmClaudeInstalled = Test-Path "$env:APPDATA\npm\claude.cmd"
    }
}

function Get-TunnelText($state) {
    if ($state.ConnectedTunnel) { "$($state.ConnectedTunnel.Name) · подключён" }
    elseif ($state.TunnelAdapters) { "$($state.TunnelAdapters[0].Name) · отключён" }
    else { 'не найден' }
}

# Режим «только через прокси»: брандмауэр пускает Claude только на 127.0.0.1, так что Claude в сети,
# лишь когда работают локальный прокси и прокси-сервер пользователя
function Get-ProxyModeSummary($state) {
    $proxyMode = $state.ProxyMode
    $upstream = $state.UpstreamHostPort
    if (-not $upstream) {
        @{ Color = 'Bad'; Glyph = 'Lock'; Title = 'Claude заблокирован'; Subtitle = 'Включён режим «только через прокси», но прокси не задан.' }
    } elseif (($state.IsVpnRequired -and -not $state.ConnectedTunnel) -or $proxyMode.Forwarder -eq 'blocked') {
        @{ Color = 'Bad'; Glyph = 'Lock'; Title = 'Claude заблокирован — VPN не включён'; Subtitle = "Без VPN к прокси $upstream не подключаемся." }
    } elseif ($proxyMode.Forwarder -ne 'running' -and (Test-Path $proxyOnlyFlagPath) -and
              ((Get-Date) - (Get-Item $proxyOnlyFlagPath).LastWriteTime).TotalSeconds -lt $PROXY_STATE_STALE_S) {
        # Режим только что включили: сторож ещё не запустил локальный прокси — это не поломка
        @{ Color = 'Warn'; Glyph = 'Shield'; Title = 'Включаю режим'; Subtitle = 'Запускаю локальный прокси, несколько секунд.' }
    } elseif ($proxyMode.Forwarder -ne 'running') {
        @{ Color = 'Bad'; Glyph = 'Warning'; Title = 'Claude заблокирован'; Subtitle = 'Локальный прокси килл-свитча не запущен.' }
    } elseif ($proxyMode.CheckError) {
        @{ Color = 'Bad'; Glyph = 'Lock'; Title = 'Прокси недоступен'; Subtitle = "Claude не в сети: $upstream — $($proxyMode.CheckError)" }
    } elseif (-not $proxyMode.ExitIp) {
        @{ Color = 'Warn'; Glyph = 'Shield'; Title = 'Проверяю прокси'; Subtitle = "Узнаю IP выхода через $upstream." }
    } elseif ($proxyMode.ClaudeSettings -ne 'ok') {
        @{ Color = 'Warn'; Glyph = 'Warning'; Title = 'Claude Code не настроен на прокси'; Subtitle = 'Не удалось изменить settings.json Claude Code — Claude Code не в сети.' }
    } elseif ($proxyMode.SystemProxy -ne 'ok') {
        # Прокси другой программы на 127.0.0.1 брандмауэр пропускает: десктоп может выйти через него, а не через ваш
        @{ Color = 'Bad'; Glyph = 'Warning'; Title = 'Прокси Windows занят'; Subtitle = 'Его задала другая программа (VPN-клиент?) — десктоп Claude может ходить через неё, а не через ваш прокси. Выключите в ней системный прокси.' }
    } else {
        $route = if ($state.ConnectedTunnel) { "через $($state.ConnectedTunnel.Name)" } else { 'без VPN, напрямую' }
        @{ Color = 'Ok'; Glyph = 'Shield'; Title = 'Защищено'; Subtitle = "Выход через прокси $upstream ($route), IP $($proxyMode.ExitIp)." }
    }
}

# Итог одной строкой: цвет и значок для меню, заголовок и пояснение для меню и /killswitch status
function Get-ProtectionSummary($state) {
    if (-not $state.IsInstalled) {
        @{ Color = 'Bad'; Glyph = 'Warning'; Title = 'Килл-свитч не установлен'; Subtitle = 'Запустите install.cmd или команду /killswitch install.' }
    } elseif ($state.IsAutostartOff) {
        @{ Color = 'Neutral'; Glyph = 'Shield'; Title = 'Защита выключена'; Subtitle = 'Claude ходит в сеть без VPN.' }
    } elseif ($state.IsPausedUntilReboot) {
        # В режиме прокси локальный прокси и настройки остаются, но правил нет — Claude может выйти и мимо них
        $pausedSubtitle = if ($state.IsProxyOnly) { 'До перезагрузки правил нет: Claude может ходить в сеть и мимо прокси, и без VPN.' }
                          else { 'До перезагрузки Claude ходит в сеть без VPN.' }
        @{ Color = 'Warn'; Glyph = 'Shield'; Title = 'Защита на паузе'; Subtitle = $pausedSubtitle }
    } elseif (-not $state.IsWatcherRunning) {
        @{ Color = 'Bad'; Glyph = 'Warning'; Title = 'Сторож не запущен'; Subtitle = 'Правила не обновляются. Перезагрузите компьютер или переустановите.' }
    } elseif ($state.ActiveRuleCount -eq 0) {
        # Зелёный щит только при реально действующих правилах. Искать exe Claude дорого — только здесь
        if (@(Get-ClaudeExePaths).Count -eq 0) {
            @{ Color = 'Neutral'; Glyph = 'Shield'; Title = 'Claude не найден'; Subtitle = 'Защита включится сама, когда Claude появится.' }
        } else {
            @{ Color = 'Bad'; Glyph = 'Warning'; Title = 'Защита не работает'; Subtitle = 'Правил блокировки нет — Claude может ходить мимо VPN.' }
        }
    } elseif ($state.IsProxyOnly) {
        Get-ProxyModeSummary $state
    } elseif ($state.ConnectedTunnel) {
        @{ Color = 'Ok'; Glyph = 'Shield'; Title = 'Защищено'; Subtitle = "Claude ходит в сеть только через $($state.ConnectedTunnel.Name)." }
    } else {
        @{ Color = 'Bad'; Glyph = 'Lock'; Title = 'Claude заблокирован'; Subtitle = 'Включите VPN — и Claude заработает.' }
    }
}

if ($LoadOnly) { return }

# Окно меню. WPF, а не WinForms: WPF векторный и не мылится на 4K и при масштабе 150–200 %.
# Цвета подставляются из палитры светлой/тёмной темы Windows через DynamicResource.
$MENU_XAML = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Claude kill-switch" Width="424" SizeToContent="Height" ResizeMode="NoResize"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        WindowStartupLocation="CenterScreen" UseLayoutRounding="True"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13">
  <Window.Resources>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Margin" Value="16,0,16,12"/>
      <Setter Property="Padding" Value="16,14"/>
      <Setter Property="CornerRadius" Value="6"/>
      <Setter Property="Background" Value="{DynamicResource Card}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource CardBorder}"/>
      <Setter Property="BorderThickness" Value="1"/>
    </Style>
    <Style x:Key="Caption" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{DynamicResource SubText}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
    </Style>
    <Style x:Key="Switch" TargetType="CheckBox">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <Grid Background="Transparent">
              <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <ContentPresenter VerticalAlignment="Center" Margin="0,0,16,0"/>
              <Border x:Name="Track" Grid.Column="1" Width="40" Height="20" CornerRadius="10" VerticalAlignment="Center"
                      BorderThickness="1" BorderBrush="{DynamicResource SwitchOff}" Background="Transparent">
                <Ellipse x:Name="Thumb" Width="12" Height="12" Margin="4,0" HorizontalAlignment="Left" Fill="{DynamicResource SwitchOff}"/>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Track" Property="Background" Value="{DynamicResource Accent}"/>
                <Setter TargetName="Track" Property="BorderBrush" Value="{DynamicResource Accent}"/>
                <Setter TargetName="Thumb" Property="Fill" Value="{DynamicResource OnAccent}"/>
                <Setter TargetName="Thumb" Property="HorizontalAlignment" Value="Right"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Field" TargetType="TextBox">
      <Setter Property="Margin" Value="0,4,0,10"/>
      <Setter Property="Padding" Value="6,4"/>
      <Setter Property="Background" Value="{DynamicResource Bg}"/>
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="CaretBrush" Value="{DynamicResource Text}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource CardBorder}"/>
    </Style>
    <Style x:Key="AccentButton" TargetType="Button">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Area" Padding="14,5" CornerRadius="4" Background="{DynamicResource Accent}">
              <ContentPresenter TextElement.Foreground="{DynamicResource OnAccent}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Area" Property="Opacity" Value="0.9"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Кнопки заголовка: значок — Content (шрифт Segoe MDL2 Assets), скругление угла — Tag -->
    <Style x:Key="TitleButton" TargetType="Button">
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Width="46" Height="36" Background="{TemplateBinding Background}"
                    CornerRadius="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}">
              <ContentPresenter TextElement.FontFamily="Segoe MDL2 Assets" TextElement.FontSize="10"
                                HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="{DynamicResource HoverBg}"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="CloseButton" TargetType="Button" BasedOn="{StaticResource TitleButton}">
      <Setter Property="Tag" Value="0,8,0,0"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#C42B1C"/>
          <Setter Property="Foreground" Value="White"/>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>

  <Border Margin="12" CornerRadius="8" Background="{DynamicResource Bg}" BorderBrush="{DynamicResource CardBorder}" BorderThickness="1">
    <Border.Effect><DropShadowEffect BlurRadius="18" ShadowDepth="3" Opacity="0.3"/></Border.Effect>
    <StackPanel>
      <Grid x:Name="TitleBar" Height="36" Background="Transparent">
        <TextBlock x:Name="TitleText" Margin="16,0" VerticalAlignment="Center" FontSize="12" Foreground="{DynamicResource SubText}"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
          <Button x:Name="MinimizeButton" Style="{StaticResource TitleButton}" Content="&#xE921;"/>
          <Button x:Name="CloseButton" Style="{StaticResource CloseButton}" Content="&#xE8BB;"/>
        </StackPanel>
      </Grid>

      <Grid Margin="20,6,20,20">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
        <Grid Width="56" Height="56" VerticalAlignment="Center">
          <Ellipse x:Name="HeroHalo" Opacity="0.16"/>
          <TextBlock x:Name="HeroGlyph" FontFamily="Segoe MDL2 Assets" FontSize="26"
                     HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Grid>
        <StackPanel Grid.Column="1" Margin="16,0,0,0" VerticalAlignment="Center">
          <TextBlock x:Name="HeroTitle" FontSize="20" FontWeight="SemiBold" Foreground="{DynamicResource Text}"/>
          <TextBlock x:Name="HeroSubtitle" Margin="0,3,0,0" Style="{StaticResource Caption}" FontSize="13"/>
        </StackPanel>
      </Grid>

      <Border x:Name="NpmWarning" Margin="16,0,16,12" Padding="14,10" CornerRadius="6" Background="{DynamicResource WarnBg}">
        <TextBlock TextWrapping="Wrap" Foreground="{DynamicResource Text}"
                   Text="Claude Code установлен через npm и работает как node.exe — килл-свитч его не блокирует. Поставьте нативную версию."/>
      </Border>

      <Border x:Name="UpdateCard" Style="{StaticResource Card}">
        <DockPanel>
          <Button x:Name="UpdateButton" DockPanel.Dock="Right" Style="{StaticResource AccentButton}" Content="Обновить" VerticalAlignment="Center"/>
          <TextBlock x:Name="UpdateText" VerticalAlignment="Center" Foreground="{DynamicResource Text}"/>
        </DockPanel>
      </Border>

      <Border Style="{StaticResource Card}">
        <StackPanel>
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
            <TextBlock Text="VPN-туннель" Margin="0,0,16,0" Foreground="{DynamicResource SubText}"/>
            <!-- Длинное имя адаптера обрезается многоточием, а не наезжает на подпись -->
            <DockPanel Grid.Column="1" HorizontalAlignment="Right">
              <Ellipse x:Name="TunnelDot" DockPanel.Dock="Left" Width="8" Height="8" Margin="0,1,8,0" VerticalAlignment="Center"/>
              <TextBlock x:Name="TunnelStateText" DockPanel.Dock="Right" Foreground="{DynamicResource Text}"/>
              <TextBlock x:Name="TunnelNameText" TextTrimming="CharacterEllipsis" Foreground="{DynamicResource Text}"/>
            </DockPanel>
          </Grid>
          <DockPanel Margin="0,10,0,0">
            <TextBlock Text="Правил брандмауэра" Foreground="{DynamicResource SubText}"/>
            <TextBlock x:Name="RuleCountText" HorizontalAlignment="Right" Foreground="{DynamicResource Text}"/>
          </DockPanel>
        </StackPanel>
      </Border>

      <!-- Свой прокси-сервер: пока не задан — поля и «Проверить»; задан — сервер, IP выхода и «Сбросить» -->
      <Border Style="{StaticResource Card}">
        <StackPanel>
          <CheckBox x:Name="ProxyOnlySwitch" Style="{StaticResource Switch}">
            <StackPanel>
              <TextBlock Text="Только через свой прокси (постоянный IP)"/>
              <TextBlock x:Name="ProxyOnlyCaption" Style="{StaticResource Caption}"/>
            </StackPanel>
          </CheckBox>
          <CheckBox x:Name="RequireVpnSwitch" Style="{StaticResource Switch}" Margin="0,12,0,0">
            <StackPanel>
              <TextBlock Text="Без VPN не выпускать"/>
              <TextBlock x:Name="RequireVpnCaption" Style="{StaticResource Caption}"/>
            </StackPanel>
          </CheckBox>
          <StackPanel x:Name="UpstreamForm" Margin="0,12,0,0">
            <TextBlock Text="Адрес прокси: https://логин:пароль@сервер:порт" Style="{StaticResource Caption}"/>
            <TextBox x:Name="UpstreamUrlBox" Style="{StaticResource Field}"/>
            <TextBlock Text="SHA-256 сертификата прокси — если сертификат свой, а не от центра сертификации" Style="{StaticResource Caption}"/>
            <TextBox x:Name="UpstreamPinBox" Style="{StaticResource Field}"/>
            <DockPanel>
              <Button x:Name="UpstreamCheckButton" DockPanel.Dock="Right" Style="{StaticResource AccentButton}" Content="Проверить" VerticalAlignment="Top"/>
              <TextBlock x:Name="UpstreamResultText" Margin="0,0,12,0" Style="{StaticResource Caption}"/>
            </DockPanel>
          </StackPanel>
          <DockPanel x:Name="UpstreamSaved" Margin="0,12,0,0">
            <Button x:Name="UpstreamResetButton" DockPanel.Dock="Right" Style="{StaticResource AccentButton}" Content="Сбросить" VerticalAlignment="Center"/>
            <TextBlock x:Name="UpstreamSavedText" Margin="0,0,12,0" VerticalAlignment="Center" Style="{StaticResource Caption}"/>
          </DockPanel>
        </StackPanel>
      </Border>

      <Border Style="{StaticResource Card}" Margin="16,0,16,16">
        <StackPanel>
          <CheckBox x:Name="ProtectionSwitch" Style="{StaticResource Switch}">
            <StackPanel>
              <TextBlock Text="Защита"/>
              <TextBlock x:Name="ProtectionCaption" Style="{StaticResource Caption}"/>
            </StackPanel>
          </CheckBox>
          <Border Height="1" Margin="0,12" Background="{DynamicResource CardBorder}"/>
          <CheckBox x:Name="AutostartSwitch" Style="{StaticResource Switch}">
            <StackPanel>
              <TextBlock Text="Запуск при входе в Windows"/>
              <TextBlock x:Name="AutostartCaption" Style="{StaticResource Caption}"/>
            </StackPanel>
          </CheckBox>
          <Border Height="1" Margin="0,12" Background="{DynamicResource CardBorder}"/>
          <CheckBox x:Name="NotificationsSwitch" Style="{StaticResource Switch}">
            <StackPanel>
              <TextBlock Text="Уведомления Windows"/>
              <TextBlock Text="О пропавшем VPN, блокировках и обновлениях" Style="{StaticResource Caption}"/>
            </StackPanel>
          </CheckBox>
        </StackPanel>
      </Border>
    </StackPanel>
  </Border>
</Window>
'@

function Show-Menu {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    $isDarkTheme = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction SilentlyContinue).AppsUseLightTheme -eq 0
    # Цвета из палитры Windows 11 (Fluent), чтобы окно выглядело как системное
    $palette = if ($isDarkTheme) {
        @{ Bg = '#202020'; Card = '#2B2B2B'; CardBorder = '#3A3A3A'; Text = '#FFFFFF'; SubText = '#ABABAB'
           Accent = '#60CDFF'; OnAccent = '#000000'; SwitchOff = '#9A9A9A'; HoverBg = '#2D2D2D'
           Ok = '#6CCB5F'; Bad = '#FF99A4'; Warn = '#FCE100'; Neutral = '#9A9A9A'; WarnBg = '#433519' }
    } else {
        @{ Bg = '#F3F3F3'; Card = '#FFFFFF'; CardBorder = '#E5E5E5'; Text = '#1B1B1B'; SubText = '#616161'
           Accent = '#005FB8'; OnAccent = '#FFFFFF'; SwitchOff = '#8A8A8A'; HoverBg = '#E5E5E5'
           Ok = '#0F7B0F'; Bad = '#C42B1C'; Warn = '#9D5D00'; Neutral = '#767676'; WarnBg = '#FFF4CE' }
    }
    $window = [Windows.Markup.XamlReader]::Parse($MENU_XAML)
    # Окно живёт в powershell.exe — без своего значка на панели задач был бы значок PowerShell.
    # icon.ico лежит рядом со скриптом (и в Program Files, и в плагине); в нём размеры от 16 до 256 px
    $iconPath = Join-Path $PSScriptRoot 'icon.ico'
    # OnLoad — прочитать в память и отпустить файл, иначе открытое окно не даст установщику заменить значок
    if (Test-Path $iconPath) {
        $window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create([Uri]::new($iconPath), 'None', 'OnLoad')
    }
    foreach ($colorName in $palette.Keys) {
        $window.Resources[$colorName] = [Windows.Media.SolidColorBrush]::new([Windows.Media.ColorConverter]::ConvertFromString($palette[$colorName]))
    }
    $ui = @{}
    $window.Title = "Claude kill-switch $VERSION"
    foreach ($elementName in 'TitleBar', 'MinimizeButton', 'CloseButton', 'HeroHalo', 'HeroGlyph', 'HeroTitle', 'HeroSubtitle', 'NpmWarning',
                             'TitleText', 'TunnelDot', 'TunnelNameText', 'TunnelStateText', 'RuleCountText', 'ProtectionSwitch', 'AutostartSwitch', 'NotificationsSwitch',
                             'UpdateCard', 'UpdateText', 'UpdateButton', 'ProtectionCaption', 'AutostartCaption', 'ProxyOnlySwitch', 'ProxyOnlyCaption',
                             'RequireVpnSwitch', 'RequireVpnCaption', 'UpstreamForm', 'UpstreamUrlBox', 'UpstreamPinBox', 'UpstreamCheckButton',
                             'UpstreamResultText', 'UpstreamSaved', 'UpstreamSavedText', 'UpstreamResetButton') {
        $ui[$elementName] = $window.FindName($elementName)
    }
    $ui.TitleText.Text = $window.Title
    # Значки шрифта Segoe MDL2 Assets
    $glyphByName = @{ Shield = [string][char]0xEA18; Lock = [string][char]0xE72E; Warning = [string][char]0xE7BA }

    $setHero = {
        param($colorName, $glyph, $title, $subtitle)
        $ui.HeroHalo.Fill = $window.Resources[$colorName]
        $ui.HeroGlyph.Foreground = $window.Resources[$colorName]
        $ui.HeroGlyph.Text = $glyph
        $ui.HeroTitle.Text = $title
        $ui.HeroSubtitle.Text = $subtitle
    }

    $applyState = {
        param($state)
        $shownTunnel = if ($state.ConnectedTunnel) { $state.ConnectedTunnel } else { $state.TunnelAdapters | Select-Object -First 1 }
        $ui.TunnelNameText.Text = if ($shownTunnel) { $shownTunnel.Name } else { '' }
        $ui.TunnelStateText.Text = if ($state.ConnectedTunnel) { ' · подключён' } elseif ($shownTunnel) { ' · отключён' } else { 'не найден' }
        $ui.TunnelDot.Fill = $window.Resources[$(if ($state.ConnectedTunnel) { 'Ok' } else { 'Bad' })]
        $ui.RuleCountText.Text = "$($state.ActiveRuleCount)"

        $summary = Get-ProtectionSummary $state
        & $setHero $summary.Color $glyphByName[$summary.Glyph] $summary.Title $summary.Subtitle

        # Пока не установлено, переключать нечего: флаги ни на что не влияют
        $ui.ProtectionSwitch.IsChecked = $state.IsInstalled -and -not $state.IsAutostartOff -and -not $state.IsPausedUntilReboot
        $ui.ProtectionSwitch.IsEnabled = $state.IsInstalled -and -not $state.IsAutostartOff
        $ui.ProtectionCaption.Text = if ($state.IsPausedUntilReboot) { 'Выключена до перезагрузки' } else { 'Если выключить — пауза до перезагрузки' }
        $ui.AutostartSwitch.IsChecked = $state.IsInstalled -and -not $state.IsAutostartOff
        $ui.AutostartSwitch.IsEnabled = $state.IsInstalled
        $ui.AutostartCaption.Text = if ($state.IsAutostartOff) { 'Защита выключена совсем' } else { 'Если выключить — защита отключится совсем' }
        # Режим включается только с проверенным прокси; выключить его можно всегда
        $ui.ProxyOnlySwitch.IsChecked = $state.IsInstalled -and $state.IsProxyOnly
        $ui.ProxyOnlySwitch.IsEnabled = $state.IsInstalled -and ($state.IsProxyOnly -or [bool]$state.UpstreamHostPort)
        $ui.ProxyOnlyCaption.Text = if (-not $state.UpstreamHostPort) { 'Сначала задайте свой прокси и нажмите «Проверить»' }
                                    elseif ($state.IsProxyOnly) { 'Весь Claude — только через прокси. Запущенные Claude Code и десктоп перезапустите' }
                                    else { 'Десктоп и Claude Code выходят в сеть только через прокси' }
        $ui.RequireVpnSwitch.IsChecked = $state.IsVpnRequired
        $ui.RequireVpnSwitch.IsEnabled = $state.IsInstalled
        $ui.RequireVpnCaption.Text = if ($state.IsVpnRequired) { 'Без VPN Claude не в сети, даже через прокси' } else { 'Без VPN — напрямую к прокси через обычный интернет' }
        $ui.UpstreamForm.Visibility = if ($state.UpstreamHostPort) { 'Collapsed' } else { 'Visible' }
        $ui.UpstreamSaved.Visibility = if ($state.UpstreamHostPort) { 'Visible' } else { 'Collapsed' }
        $ui.UpstreamSavedText.Text = "Прокси $($state.UpstreamHostPort)$(if ($state.ProxyMode.ExitIp) { " · IP выхода $($state.ProxyMode.ExitIp)" })"
        $ui.NotificationsSwitch.IsChecked = $state.IsInstalled -and -not $state.IsNotificationsOff
        $ui.NotificationsSwitch.IsEnabled = $state.IsInstalled
        $ui.NpmWarning.Visibility = if ($state.IsNpmClaudeInstalled) { 'Visible' } else { 'Collapsed' }
        $ui.UpdateCard.Visibility = if ($state.AvailableUpdateVersion) { 'Visible' } else { 'Collapsed' }
        $ui.UpdateText.Text = "Доступна версия $($state.AvailableUpdateVersion)"
    }

    # Опрос состояния — около 0,6 с (CIM-запросы к сети и планировщику). В потоке окна он подвешивал бы окно
    # каждые 5 с, поэтому идёт в отдельном потоке; таймер окна только забирает готовый результат
    $stateRunspace = [runspacefactory]::CreateRunspace()
    $stateRunspace.Open()
    $functionsLoader = [powershell]::Create()
    $functionsLoader.Runspace = $stateRunspace
    [void]$functionsLoader.AddScript(". '$($PSCommandPath.Replace("'", "''"))' -LoadOnly").Invoke()
    $functionsLoader.Dispose()
    # IsStale: флаг поменяли, пока опрос шёл, — его результат устарел, опрашиваем заново
    $refresh = @{ Worker = $null; Pending = $null; IsStale = $false; NextStartTime = [datetime]::MinValue }
    $refreshStatus = {
        if ($refresh.Pending) { $refresh.IsStale = $true }
        $refresh.NextStartTime = [datetime]::MinValue
    }
    $pollState = {
        if ($refresh.Pending) {
            if (-not $refresh.Pending.IsCompleted) { return }
            $state = $refresh.Worker.EndInvoke($refresh.Pending) | Select-Object -First 1
            $refresh.Worker.Dispose()
            $refresh.Pending = $null
            if ($refresh.IsStale) { $refresh.IsStale = $false }
            elseif ($state) { & $applyState $state }
        }
        if ((Get-Date) -ge $refresh.NextStartTime) {
            $refresh.Worker = [powershell]::Create()
            $refresh.Worker.Runspace = $stateRunspace
            [void]$refresh.Worker.AddScript('Get-KillSwitchState')
            $refresh.Pending = $refresh.Worker.BeginInvoke()
            $refresh.NextStartTime = (Get-Date).AddMilliseconds($MENU_REFRESH_PERIOD_MS)
        }
    }

    # «Проверить» ходит в сеть до 15 с — в отдельном потоке; сохраняем адрес, только если IP выхода получен
    $upstreamCheck = @{ Worker = $null; Pending = $null; Url = $null; Pin = $null }
    $pollUpstreamCheck = {
        if (-not $upstreamCheck.Pending -or -not $upstreamCheck.Pending.IsCompleted) { return }
        $result = $upstreamCheck.Worker.EndInvoke($upstreamCheck.Pending) | Select-Object -First 1
        $upstreamCheck.Worker.Runspace.Dispose()
        $upstreamCheck.Worker.Dispose()
        $upstreamCheck.Pending = $null
        $ui.UpstreamCheckButton.IsEnabled = $true
        if ($result.ExitIp) {
            Save-UpstreamConfig $upstreamCheck.Url $upstreamCheck.Pin
            $ui.UpstreamUrlBox.Text = ''
            $ui.UpstreamPinBox.Text = ''
            $ui.UpstreamResultText.Text = ''
            & $refreshStatus
        } else {
            $ui.UpstreamResultText.Text = "Не работает: $($result.Error)"
        }
        $upstreamCheck.Url = $null
    }
    $ui.UpstreamCheckButton.Add_Click({
        $url = $ui.UpstreamUrlBox.Text.Trim()
        if (-not $url) { $ui.UpstreamResultText.Text = 'Введите адрес прокси.'; return }
        $upstreamCheck.Url = $url
        $upstreamCheck.Pin = $ui.UpstreamPinBox.Text.Trim()
        $ui.UpstreamResultText.Text = 'Проверяю…'
        $ui.UpstreamCheckButton.IsEnabled = $false
        $upstreamCheck.Worker = [powershell]::Create()
        [void]$upstreamCheck.Worker.AddScript(". '$($PSCommandPath.Replace("'", "''"))' -LoadOnly; Test-Upstream `$args[0] `$args[1]").AddArgument($url).AddArgument($upstreamCheck.Pin)
        $upstreamCheck.Pending = $upstreamCheck.Worker.BeginInvoke()
    })
    # Пароль по http уходит открытым — предупреждаем, пока адрес вводят
    $ui.UpstreamUrlBox.Add_TextChanged({
        if (-not $upstreamCheck.Pending) {
            $ui.UpstreamResultText.Text = if ($ui.UpstreamUrlBox.Text.Trim() -match '^http://') { 'Внимание: по http:// логин и пароль уходят к прокси незашифрованными.' } else { '' }
        }
    })
    # Сброс: режим выключен, адрес с паролем удалён. Настройки Windows и Claude Code вернёт сторож
    $ui.UpstreamResetButton.Add_Click({
        Remove-Item $proxyOnlyFlagPath, $upstreamConfigPath -ErrorAction SilentlyContinue
        & $refreshStatus
    })
    $ui.RequireVpnSwitch.Add_Click({
        if ($ui.RequireVpnSwitch.IsChecked) { Remove-Item $requireVpnOffFlagPath -ErrorAction SilentlyContinue }
        else { New-Item -ItemType File -Force $requireVpnOffFlagPath | Out-Null }
        & $refreshStatus
    })

    # Click, а не Checked/Unchecked: те срабатывают и когда refreshStatus сам выставляет переключатель
    $ui.ProtectionSwitch.Add_Click({
        if ($ui.ProtectionSwitch.IsChecked) { Remove-Item $pausedUntilRebootFlagPath -ErrorAction SilentlyContinue }
        else { New-Item -ItemType File -Force $pausedUntilRebootFlagPath | Out-Null }
        & $refreshStatus
    })
    $ui.AutostartSwitch.Add_Click({
        if ($ui.AutostartSwitch.IsChecked) {
            Remove-Item $autostartOffFlagPath -ErrorAction SilentlyContinue
            # Задача запускается от имени пользователя, UAC не нужен
            Start-ScheduledTask -TaskName $TASK_NAME
        } else {
            # Сторож увидит флаг, снимет правила и завершится; при входе в Windows — так же
            New-Item -ItemType File -Force $autostartOffFlagPath | Out-Null
        }
        & $refreshStatus
    })
    $ui.ProxyOnlySwitch.Add_Click({
        if ($ui.ProxyOnlySwitch.IsChecked) { New-Item -ItemType File -Force $proxyOnlyFlagPath | Out-Null }
        else { Remove-Item $proxyOnlyFlagPath -ErrorAction SilentlyContinue }
        & $refreshStatus
    })
    $ui.NotificationsSwitch.Add_Click({
        if ($ui.NotificationsSwitch.IsChecked) { Remove-Item $notificationsOffFlagPath -ErrorAction SilentlyContinue }
        else { New-Item -ItemType File -Force $notificationsOffFlagPath | Out-Null }
        & $refreshStatus
    })
    # Окно закрываем: установщик в конце откроет его заново, уже новой версии
    $ui.UpdateButton.Add_Click({
        try {
            Start-ScheduledTask -TaskName $UPDATE_TASK_NAME -ErrorAction Stop
            $window.Close()
        } catch {
            Show-Toast 'Не удалось запустить обновление' 'Скачайте новую версию со страницы проекта на GitHub и запустите install.cmd.' -EvenIfMuted
        }
    })
    $ui.MinimizeButton.Add_Click({ $window.WindowState = 'Minimized' })
    $ui.CloseButton.Add_Click({ $window.Close() })
    $ui.TitleBar.Add_MouseLeftButtonDown({ $window.DragMove() })
    $window.Add_KeyDown({ if ($_.Key -eq 'Escape') { $window.Close() } })
    $window.Add_Loaded({ $window.Activate() })

    $refreshTimer = New-Object Windows.Threading.DispatcherTimer
    $refreshTimer.Interval = [TimeSpan]::FromMilliseconds($MENU_POLL_PERIOD_MS)
    $refreshTimer.Add_Tick($pollState)
    $refreshTimer.Add_Tick($pollUpstreamCheck)
    # Первый раз — сразу, чтобы окно не открылось пустым
    & $applyState (Get-KillSwitchState)
    $refresh.NextStartTime = (Get-Date).AddMilliseconds($MENU_REFRESH_PERIOD_MS)
    $refreshTimer.Start()
    # Сторож проверяет релизы раз в сутки от своего запуска — при открытии окна проверяем сразу.
    # Флаг подхватит обычный опрос состояния; поток не ждём, он закончится сам (таймаут 10 с)
    $updateCheck = [powershell]::Create()
    [void]$updateCheck.AddScript(". '$($PSCommandPath.Replace("'", "''"))' -LoadOnly; [void](Update-AvailableUpdateFlag)").BeginInvoke()
    [void]$window.ShowDialog()
    $refreshTimer.Stop()
    $stateRunspace.Dispose()
}

if ($Menu) {
    New-Item -ItemType Directory -Force $stateDir | Out-Null
    Show-Menu
    return
}
if ($OpenMenu) {
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Menu"
    return
}
if ($StartInstall) {
    # Без -WindowStyle Hidden: при отказе в UAC install.ps1 пишет об этом и ждёт Enter — в скрытом окне он повис бы
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\install.ps1`""
    return
}
if ($StartDesktop) {
    # Мост сессий Code внутри десктопа ходит fetch'ем Node: прокси Windows и egressProxyUrl он не видит, только
    # переменные окружения (NODE_USE_ENV_PROXY — с Node 24). Десктоп получает их от Update.exe
    $env:HTTPS_PROXY = $FORWARDER_URL
    $env:HTTP_PROXY = $FORWARDER_URL
    $env:NO_PROXY = 'localhost,127.0.0.1,::1'
    $env:NODE_USE_ENV_PROXY = '1'
    Start-Process $DESKTOP_UPDATE_EXE_PATH '--processStart claude.exe'
    return
}
if ($Update) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        try { Start-ScheduledTask -TaskName $UPDATE_TASK_NAME -ErrorAction Stop }
        catch { Show-Toast 'Не удалось запустить обновление' 'Скачайте новую версию со страницы проекта на GitHub и запустите install.cmd.' -EvenIfMuted }
        return
    }
    # Качаем в Program Files: туда без прав администратора не записать, и чужая программа не подменит
    # скачанный установщик, пока он ждёт запуска (в %TEMP% это было бы возможно)
    $updateDir = Join-Path $env:ProgramFiles 'ClaudeKillSwitch\update'
    Remove-Item $updateDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $updateDir | Out-Null
    $zipPath = Join-Path $updateDir 'claude-vpn-killswitch.zip'
    # Окно уже закрыто, а скачивание — не мгновенно: говорим, что работа идёт
    Show-Toast 'Обновление Claude kill-switch' 'Скачиваю и устанавливаю новую версию. Потом откроется окно.' -EvenIfMuted
    try {
        Invoke-WebRequest $LATEST_RELEASE_ZIP_URL -OutFile $zipPath -UseBasicParsing -TimeoutSec $UPDATE_DOWNLOAD_TIMEOUT_S
        Expand-Archive $zipPath $updateDir
    } catch {
        Remove-Item $updateDir -Recurse -Force -ErrorAction SilentlyContinue
        Show-Toast 'Не удалось скачать обновление' 'Проверьте интернет и попробуйте ещё раз.' -EvenIfMuted
        return
    }
    # В архиве всё лежит в папке claude-vpn-killswitch. Установщик выполняем здесь же: права уже есть, UAC не нужен.
    # Он перезапустит сторожа (это другая задача) и в конце откроет окно
    $downloadedInstallScriptPath = (Get-ChildItem $updateDir -Recurse -Filter install.ps1 | Select-Object -First 1).FullName
    & $downloadedInstallScriptPath
    Remove-Item $updateDir -Recurse -Force -ErrorAction SilentlyContinue
    return
}
if ($Status) {
    # Claude Code читает вывод как UTF-8, а консоль PowerShell 5.1 по умолчанию пишет в кодировке OEM
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $state = Get-KillSwitchState
    $summary = Get-ProtectionSummary $state
    # Прокси — только «сервер:порт», без логина и пароля. IP выхода — только когда режим действительно работает (зелёный щит)
    $proxyHostPort = if ($state.IsProxyOnly) { $state.UpstreamHostPort } else { $null }
    $exitIp = if ($state.IsProxyOnly -and $summary.Color -eq 'Ok') { $state.ProxyMode.ExitIp } else { $null }
    $forwarderState = if ($state.IsProxyOnly) { $state.ProxyMode.Forwarder } else { $null }
    if ($Json) {
        @{ color = $summary.Color; title = $summary.Title; subtitle = $summary.Subtitle
           tunnel = Get-TunnelText $state; ruleCount = $state.ActiveRuleCount; version = $VERSION
           proxyOnly = $state.IsProxyOnly; requireVpn = $state.IsVpnRequired; proxy = $proxyHostPort; exitIp = $exitIp
           forwarder = $forwarderState } | ConvertTo-Json -Compress
        return
    }
    "$($summary.Title). $($summary.Subtitle)"
    "VPN-туннель: $(Get-TunnelText $state)"
    if ($state.IsProxyOnly) {
        "Только через прокси: $(if ($proxyHostPort) { $proxyHostPort } else { 'прокси не задан' }) · локальный прокси: $(if ($forwarderState) { $forwarderState } else { 'stopped' })" +
            "$(if ($exitIp) { " · IP выхода $exitIp" }) · без VPN $(if ($state.IsVpnRequired) { 'не выпускать' } else { 'напрямую' })"
    }
    "Правил брандмауэра: $($state.ActiveRuleCount)"
    "Найдено программ Claude: $(@(Get-ClaudeExePaths).Count)"
    "Версия килл-свитча: $VERSION"
    if ($state.AvailableUpdateVersion) { "Доступна версия $($state.AvailableUpdateVersion) — обновить можно в окне: /killswitch menu." }
    if ($state.IsNpmClaudeInstalled) { 'Внимание: Claude Code установлен через npm (node.exe) — килл-свитч его не блокирует.' }
    return
}

# На каждый exe два правила: все адаптеры, кроме туннеля, по именам — и все подключения удалённого доступа
# (PPPoE, встроенный VPN Windows) по типу: своего адаптера у них нет, по имени их брандмауэр не всегда принимает.
# Wintun, TAP и другие адаптеры VPN-клиентов к удалённому доступу не относятся.
# В режиме «только через прокси» вместо них одно правило: всё, кроме loopback, на любом адаптере —
# Claude может только к локальному прокси на 127.0.0.1. Loopback исключён явно, а не по умолчанию брандмауэра
function New-ClaudeBlockRules($claudeExePaths, $blockedAdapterNames, $isProxyMode) {
    foreach ($claudeExePath in $claudeExePaths) {
        if ($isProxyMode) {
            New-NetFirewallRule -DisplayName "$RULE_GROUP - $claudeExePath (только прокси)" -Group $RULE_GROUP `
                -Direction Outbound -Action Block -Program $claudeExePath `
                -RemoteAddress $NON_LOOPBACK_ADDRESSES -ErrorAction Stop | Out-Null
            continue
        }
        if ($blockedAdapterNames.Count -gt 0) {
            New-NetFirewallRule -DisplayName "$RULE_GROUP - $claudeExePath" -Group $RULE_GROUP `
                -Direction Outbound -Action Block -Program $claudeExePath `
                -InterfaceAlias $blockedAdapterNames -ErrorAction Stop | Out-Null
        }
        New-NetFirewallRule -DisplayName "$RULE_GROUP - $claudeExePath (удалённый доступ)" -Group $RULE_GROUP `
            -Direction Outbound -Action Block -Program $claudeExePath `
            -InterfaceType RemoteAccess -ErrorAction Stop | Out-Null
    }
}

# Прокси Windows (по нему ходит десктоп): PAC локального прокси. Чужой прокси — VPN-клиент в режиме
# «системный прокси» — не перезаписываем, а сообщаем в состоянии. Что стояло раньше — в резервной копии
function Set-ForwarderSystemProxy {
    $current = [KsProxy]::GetSystemProxy()
    $hasManualProxy = [bool]($current.Flags -band $PROXY_TYPE_PROXY)
    $hasPac = ($current.Flags -band $PROXY_TYPE_AUTO_PROXY_URL) -and $current.AutoConfigUrl
    if ($hasPac -and $current.AutoConfigUrl -eq $PAC_URL -and -not $hasManualProxy) { return 'ok' }
    if ($hasManualProxy -or $hasPac) { return 'foreign' }
    if (-not (Test-Path $systemProxyBackupPath)) { $current | ConvertTo-Json | Set-Content $systemProxyBackupPath -Encoding UTF8 }
    # «Автоматическое определение параметров» оставляем, как было
    $flags = $PROXY_TYPE_DIRECT -bor $PROXY_TYPE_AUTO_PROXY_URL -bor ($current.Flags -band $PROXY_TYPE_AUTO_DETECT)
    [KsProxy]::SetSystemProxy($flags, $current.Server, $current.Bypass, $PAC_URL)
    'ok'
}

# Десктоп по PAC пускал в прокси только домены Claude, а запросы Node его главного процесса (мост сессий Code)
# PAC не видят вовсе — всё это шло мимо и упиралось в правило. egressProxyUrl — его корпоративная настройка:
# весь трафик десктопа на локальный прокси. Читается при запуске десктопа. Прокси организации не трогаем
function Set-ForwarderDesktopPolicy {
    $currentEgressProxy = (Get-ItemProperty $DESKTOP_POLICY_KEY -ErrorAction SilentlyContinue).egressProxyUrl
    if ($currentEgressProxy) { return }
    # Не New-Item -Force: на существующем ключе он стёр бы остальные настройки
    if (-not (Test-Path $DESKTOP_POLICY_KEY)) { New-Item $DESKTOP_POLICY_KEY -Force | Out-Null }
    Set-ItemProperty $DESKTOP_POLICY_KEY egressProxyUrl $FORWARDER_URL
}

# Перед каждой правкой settings.json — копия рядом с меткой времени; без копии не пишем
function Write-ClaudeSettings($newText) {
    if (Test-Path $claudeSettingsPath) { Copy-Item $claudeSettingsPath "$claudeSettingsPath.bak-$(Get-Date -Format yyyyMMdd-HHmmss)" -Force -ErrorAction Stop }
    New-Item -ItemType Directory -Force (Split-Path $claudeSettingsPath) | Out-Null
    [IO.File]::WriteAllText($claudeSettingsPath, $newText, [Text.UTF8Encoding]::new($false))
}

# Claude Code: HTTPS_PROXY и HTTP_PROXY — на локальный прокси, в NO_PROXY — localhost. Подействует
# при следующем запуске Claude Code. Прежние значения — в резервной копии
function Set-ForwarderClaudeSettings {
    try {
        $settingsText = if (Test-Path $claudeSettingsPath) { Get-Content $claudeSettingsPath -Raw -Encoding UTF8 } else { '' }
        $current = [KsProxy]::GetEnv($settingsText, $CLAUDE_ENV_PROXY_NAMES)
        $noProxy = @(@("$($current[2])" -split ',') + 'localhost', '127.0.0.1' | ForEach-Object Trim | Where-Object { $_ } | Select-Object -Unique) -join ','
        $wanted = @($FORWARDER_URL, $FORWARDER_URL, $noProxy)
        if (($current -join "`n") -eq ($wanted -join "`n")) { return 'ok' }
        # По строке на переменную, пустая — переменной не было
        if (-not (Test-Path $claudeEnvBackupPath)) { Set-Content $claudeEnvBackupPath -Encoding UTF8 -Value @($current | ForEach-Object { "$_" }) }
        Write-ClaudeSettings ([KsProxy]::SetEnv($settingsText, $CLAUDE_ENV_PROXY_NAMES, $wanted))
        'ok'
    } catch {
        'error'
    }
}

# Режим выключен: вернуть прокси Windows и env Claude Code, как было, — если их с тех пор не поменял кто-то другой
# Копию удаляем только после удачного возврата: иначе прежние настройки потерялись бы навсегда.
# Возвращает, удалось ли всё (неудачное повторим на следующем цикле сторожа)
function Restore-ProxyModeSettings {
    $isRestored = $true
    if (Test-Path $systemProxyBackupPath) {
        try {
            Initialize-ProxyType
            $previous = Get-Content $systemProxyBackupPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
            if ([KsProxy]::GetSystemProxy().AutoConfigUrl -eq $PAC_URL) {
                [KsProxy]::SetSystemProxy([int]$previous.Flags, $previous.Server, $previous.Bypass, $previous.AutoConfigUrl)
            }
            Remove-Item $systemProxyBackupPath -ErrorAction Stop
        } catch {
            $isRestored = $false
        }
    }
    if (Test-Path $claudeEnvBackupPath) {
        try {
            Initialize-ProxyType
            $previous = @(Get-Content $claudeEnvBackupPath -Encoding UTF8 -ErrorAction Stop)
            $settingsText = Get-Content $claudeSettingsPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($settingsText -and [KsProxy]::GetEnv($settingsText, $CLAUDE_ENV_PROXY_NAMES)[0] -eq $FORWARDER_URL) {
                Write-ClaudeSettings ([KsProxy]::SetEnv($settingsText, $CLAUDE_ENV_PROXY_NAMES, [string[]]$previous))
            }
            Remove-Item $claudeEnvBackupPath -ErrorAction Stop
        } catch {
            $isRestored = $false
        }
    }
    if ((Get-ItemProperty $DESKTOP_POLICY_KEY -ErrorAction SilentlyContinue).egressProxyUrl -eq $FORWARDER_URL) {
        try { Remove-ItemProperty $DESKTOP_POLICY_KEY egressProxyUrl -ErrorAction Stop } catch { $isRestored = $false }
    }
    Remove-Item $proxyStatePath -ErrorAction SilentlyContinue
    $isRestored
}

# Для удаления (install.ps1 -Uninstall): сторож уже остановлен, вернуть настройки Windows и Claude Code.
# Код 1 — не удалось: установщик тогда оставит папку с резервными копиями
if ($RestoreProxy) {
    if (-not (Restore-ProxyModeSettings)) { exit 1 }
    return
}

# Пускать ли локальный прокси к серверу: «Без VPN не выпускать» и есть ли VPN. Индексы адаптеров — для мгновенной
# реакции самого прокси на пропажу VPN
function Set-ForwarderVpnGate($proxy, $isVpnRequired, $connectedTunnels) {
    $proxy.VpnInterfaceIndexes = if ($isVpnRequired) { [int[]]@($connectedTunnels | ForEach-Object { $_.ifIndex }) } else { $null }
    $proxy.IsBlocked = $isVpnRequired -and @($connectedTunnels).Count -eq 0
}

# Десктоп, запущенный ярлыком или автозапуском, — без переменных прокси, и его Node упирается в правило.
# Если среди заблокированных его главный процесс (без --type=), закрываем десктоп и запускаем задачей с переменными.
# Процессы, запущенные после нашего перезапуска, не трогаем: значит, не помогло, и по кругу перезапускать нельзя.
# Возвращает, перезапустили ли
function Restart-DesktopWithProxyEnv($blockedProcessIds, $lastRestartTime) {
    if (-not (Test-Path $DESKTOP_UPDATE_EXE_PATH) -or -not (Get-ScheduledTask -TaskName $DESKTOP_TASK_NAME -ErrorAction SilentlyContinue)) {
        return $false
    }
    $desktopMainProcess = @($blockedProcessIds | ForEach-Object { Get-CimInstance Win32_Process -Filter "ProcessId=$_" -ErrorAction SilentlyContinue } |
        Where-Object { $_.CommandLine -notmatch '--type=' -and (-not $lastRestartTime -or $_.CreationDate -lt $lastRestartTime) }) |
        Select-Object -First 1
    if (-not $desktopMainProcess) { return $false }
    Get-Process claude -ErrorAction SilentlyContinue | Where-Object Path -eq $desktopMainProcess.ExecutablePath |
        Stop-Process -Force -PassThru | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
    Start-ScheduledTask -TaskName $DESKTOP_TASK_NAME
    $true
}

# После перезагрузки пауза снимается
Remove-Item $pausedUntilRebootFlagPath -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $stateDir | Out-Null

$nextUpdateCheckTime = [datetime]::MinValue

$lastAppliedRulesKey = ''
$wasTunnelWarningShown = $false
# Локальный прокси живёт в процессе сторожа, в потоках .NET — между циклами его держит эта переменная
$forwarder = $null
$forwarderKey = ''
$nextExitCheckTime = [datetime]::MinValue
$wasForwarderBlocked = $false
$wasUpstreamDownShown = $false
$lastExitIp = (Get-ProxyModeState).LastExitIp
# Блокировки, случившиеся до запуска сторожа, не показываем
$lastSeenSecurityRecordId = [long](Get-WinEvent -LogName Security -MaxEvents 1 -ErrorAction SilentlyContinue).RecordId
$lastBlockedToastTime = [datetime]::MinValue
$lastDesktopRestartTime = $null
while ($true) {
    try {
        # Защита выключена совсем: снимаем правила и выходим с кодом 0, чтобы планировщик не перезапускал
        if (Test-Path $autostartOffFlagPath) {
            Remove-NetFirewallRule -Group $RULE_GROUP -ErrorAction SilentlyContinue
            # Переключатель могли вернуть, пока снимали правила: тогда окно не смогло запустить задачу
            # (она ещё работала) — остаёмся и ставим правила заново
            if (Test-Path $autostartOffFlagPath) {
                if ($forwarder) { $forwarder.Stop() }
                [void](Restore-ProxyModeSettings)
                exit 0
            }
            $lastAppliedRulesKey = ''
        }
        $isKillSwitchOn = -not (Test-Path $pausedUntilRebootFlagPath)
        $isProxyMode = Test-Path $proxyOnlyFlagPath
        $isVpnRequired = -not (Test-Path $requireVpnOffFlagPath)
        # Сначала — есть ли VPN, и сразу сообщить локальному прокси: решать, выпускать ли без VPN, может только он.
        # Не смогли узнать — считаем, что VPN нет
        try {
            $tunnelPattern = Get-TunnelAdapterPattern
            $allAdapters = @(Get-NetAdapter)
            $tunnelAdapters = @($allAdapters | Where-Object InterfaceDescription -match $tunnelPattern)
            $connectedTunnels = @($tunnelAdapters | Where-Object { Test-TunnelConnected $_ })
            $isTunnelUp = $connectedTunnels.Count -gt 0
            if ($forwarder) { Set-ForwarderVpnGate $forwarder $isVpnRequired $connectedTunnels }
        } catch {
            if ($forwarder) { $forwarder.IsBlocked = $true }
            throw
        }
        $claudeExePaths = Get-ClaudeExePaths
        # Блокируем все адаптеры, кроме туннеля, — так закрыт и новый адаптер (раздача с телефона)
        $blockedAdapterNames = @($allAdapters | Where-Object InterfaceDescription -notmatch $tunnelPattern | ForEach-Object Name | Sort-Object)

        $rulesKey = "$isKillSwitchOn|$isProxyMode|$($claudeExePaths -join ';')|$($blockedAdapterNames -join ';')"
        if ($rulesKey -ne $lastAppliedRulesKey) {
            $outdatedRules = @(Get-NetFirewallRule -Group $RULE_GROUP -ErrorAction SilentlyContinue)
            # Сначала новые правила, потом удаляем старые — чтобы не было момента без блокировки
            if ($isKillSwitchOn) {
                New-ClaudeBlockRules $claudeExePaths $blockedAdapterNames $isProxyMode
            }
            $outdatedRules | Remove-NetFirewallRule -ErrorAction SilentlyContinue
            $lastAppliedRulesKey = $rulesKey
        }

        # После правил и в своём try: что бы ни случилось с прокси, правила уже стоят
        try {
            $upstream = if ($isProxyMode) { Get-UpstreamConfig } else { $null }
            if ($upstream) {
                Initialize-ProxyType
                $upstreamKey = "$($upstream.Url)|$($upstream.Pin)"
                # Упал, сменился адрес прокси — запускаем заново (Stop рвёт и туннели старого)
                if (-not $forwarder -or -not $forwarder.IsRunning -or $forwarderKey -ne $upstreamKey) {
                    if ($forwarder) { $forwarder.Stop() }
                    $forwarder = $null
                    $newForwarder = [KsProxy]::new($upstream.Url, $upstream.Pin, $FORWARDER_PORT, (Get-ProxyPac))
                    Set-ForwarderVpnGate $newForwarder $isVpnRequired $connectedTunnels
                    $newForwarder.Start()
                    $forwarder = $newForwarder
                    $forwarderKey = $upstreamKey
                    $nextExitCheckTime = [datetime]::MinValue
                }
                if ($wasForwarderBlocked -and -not $forwarder.IsBlocked) { $nextExitCheckTime = [datetime]::MinValue }
                $wasForwarderBlocked = $forwarder.IsBlocked
                if (-not $forwarder.IsBlocked -and (Get-Date) -ge $nextExitCheckTime) {
                    $forwarder.StartExitCheck()
                    $nextExitCheckTime = (Get-Date).AddMinutes($EXIT_CHECK_PERIOD_MIN)
                }
                $systemProxyState = try { Set-ForwarderSystemProxy } catch { 'error' }
                $claudeSettingsState = Set-ForwarderClaudeSettings
                try { Set-ForwarderDesktopPolicy } catch { }

                # Уведомления — по одному на каждое событие. Флаг ставим до показа: сбой уведомления не должен повторять его
                $isUpstreamDown = -not $forwarder.IsBlocked -and [bool]$forwarder.CheckError
                $isUpstreamDownToastNeeded = $isUpstreamDown -and -not $wasUpstreamDownShown
                $wasUpstreamDownShown = $isUpstreamDown
                if ($isUpstreamDownToastNeeded) {
                    Show-Toast 'Прокси недоступен' "Claude не в сети: $($upstream.HostPort) — $($forwarder.CheckError)"
                }
                $exitIp = $forwarder.ExitIp
                $previousExitIp = $lastExitIp
                if ($exitIp) { $lastExitIp = $exitIp }
                if ($exitIp -and $previousExitIp -and $exitIp -ne $previousExitIp) {
                    Show-Toast 'Сменился IP выхода Claude' "Теперь $exitIp, раньше был $previousExitIp. Проверьте свой прокси-сервер."
                }

                $forwarderStateText = if (-not $forwarder.IsRunning) { 'stopped' } elseif ($forwarder.IsBlocked) { 'blocked' } else { 'running' }
                $proxyStateJson = @{ updatedAt = (Get-Date).ToString('o'); forwarder = $forwarderStateText; exitIp = $exitIp
                    checkError = $forwarder.CheckError; systemProxy = $systemProxyState; claudeSettings = $claudeSettingsState
                    lastExitIp = $lastExitIp } | ConvertTo-Json
                # Через временный файл: окно и статус не прочитают недописанный
                [IO.File]::WriteAllText("$proxyStatePath.tmp", $proxyStateJson, [Text.UTF8Encoding]::new($false))
                Move-Item "$proxyStatePath.tmp" $proxyStatePath -Force
            } else {
                if ($forwarder) { $forwarder.Stop() }
                $forwarder = $null
                $forwarderKey = ''
                [void](Restore-ProxyModeSettings)
            }
        } catch {
            # Порт занят и т. п.: Claude просто не в сети (правила не пускают), повторим на следующем цикле.
            # Работающий прокси при этом не перезапускаем
        }

        $isClaudeRunning = [bool](Get-Process claude -ErrorAction SilentlyContinue)
        # Без VPN напрямую к прокси — разрешено пользователем, предупреждать не о чем
        $isVpnNeeded = -not $isProxyMode -or $isVpnRequired
        $isTunnelWarningNeeded = $isKillSwitchOn -and $isVpnNeeded -and $isClaudeRunning -and -not $isTunnelUp
        # Уведомляем один раз на каждое пропадание туннеля, а не каждые 5 секунд
        $isTunnelToastNeeded = $isTunnelWarningNeeded -and -not $wasTunnelWarningShown
        $wasTunnelWarningShown = $isTunnelWarningNeeded
        if ($isTunnelToastNeeded) {
            Show-Toast 'VPN не включён' 'Запросы Claude заблокированы. Включите VPN.'
        }

        $newOutboundBlocksXPath = "*[System[EventID=$BLOCKED_CONNECTION_EVENT_ID and EventRecordID>$lastSeenSecurityRecordId]]" +
            " and *[EventData[Data[@Name='Direction']='$OUTBOUND_DIRECTION']]"
        $newOutboundBlocks = @(Get-WinEvent -LogName Security -FilterXPath $newOutboundBlocksXPath -ErrorAction SilentlyContinue)
        if ($newOutboundBlocks.Count -gt 0) {
            $lastSeenSecurityRecordId = ($newOutboundBlocks | Measure-Object RecordId -Maximum).Maximum
            # В журнале путь вида \device\harddiskvolume3\users\...\claude.exe — сравниваем без буквы диска
            $claudeExePathsWithoutDrive = @($claudeExePaths | ForEach-Object { $_.Substring(2).ToLower() })
            $blockedClaudeConnection = $newOutboundBlocks | Where-Object {
                $blockedAppPath = "$($_.Properties[1].Value)".ToLower()
                # Мультикаст и широковещание (mDNS 224.0.0.251 / ff02::fb от Chromium) не покидают локальную сеть
                # и в туннель уйти не могут — блок правильный, но уведомлять не о чем
                "$($_.Properties[5].Value)" -notmatch $LOCAL_ONLY_DESTINATION_PATTERN -and
                @($claudeExePathsWithoutDrive | Where-Object { $blockedAppPath.EndsWith($_) }).Count -gt 0
            } | Select-Object -First 1
            if ($isProxyMode) {
                $blockedDesktopProcessIds = @($newOutboundBlocks | Where-Object {
                        "$($_.Properties[1].Value)" -match $DESKTOP_EXE_IN_AUDIT_PATTERN -and
                        "$($_.Properties[5].Value)" -notmatch $LOCAL_ONLY_DESTINATION_PATTERN } |
                    ForEach-Object { [int]$_.Properties[0].Value } | Select-Object -Unique)
                if ($blockedDesktopProcessIds.Count -gt 0 -and (Restart-DesktopWithProxyEnv $blockedDesktopProcessIds $lastDesktopRestartTime)) {
                    $lastDesktopRestartTime = Get-Date
                    # Вместо уведомления о блокировке — о перезапуске
                    $lastBlockedToastTime = Get-Date
                    Show-Toast 'Десктоп Claude перезапущен' 'Его встроенный Claude Code ходил мимо прокси. Теперь — через прокси.'
                }
            }
            $isBlockedToastCooledDown = ((Get-Date) - $lastBlockedToastTime).TotalSeconds -ge $BLOCKED_TOAST_COOLDOWN_S
            if ($blockedClaudeConnection -and $isBlockedToastCooledDown) {
                $blockedAppName = Split-Path "$($blockedClaudeConnection.Properties[1].Value)" -Leaf
                $blockedDestination = "$($blockedClaudeConnection.Properties[5].Value):$($blockedClaudeConnection.Properties[6].Value)"
                $lastBlockedToastTime = Get-Date
                Show-Toast 'Запрос Claude заблокирован' "$blockedAppName → $blockedDestination пытался выйти в сеть мимо $(if ($isProxyMode) { 'прокси' } else { 'VPN' }). Ничего не ушло."
            }
        }

        # После правил: GitHub может отвечать долго, а правила ждать не должны
        if ((Get-Date) -ge $nextUpdateCheckTime) {
            $isUpdateCheckDone = Update-AvailableUpdateFlag
            $nextUpdateCheckTime = if ($isUpdateCheckDone) { (Get-Date).AddHours($UPDATE_CHECK_PERIOD_H) }
                                   else { (Get-Date).AddMinutes($UPDATE_RETRY_PERIOD_MIN) }
        }
    } catch {
        # Не смогли применить правила (адаптер пропал посреди цикла и т.п.) — повторим на следующем цикле
        $lastAppliedRulesKey = ''
    }
    Start-Sleep -Seconds $POLL_PERIOD_S
}
