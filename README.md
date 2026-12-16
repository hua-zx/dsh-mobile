# dsh-mobile

把 [DeepSeek Harness](https://github.com/deepseek-ai)（DSH）的 Web 界面装进安卓手机的一个很小的 WebView 壳，让手机上也能和电脑上的 DSH agent 聊天，并让它继续用 CUA 操作这台电脑。

> 非官方、个人项目雏形。只在一台 Windows 电脑 + DeepSeek Harness Desktop 0.3.0-rc.2 + 一台 vivo/iQOO（Android 16）上验证过。

## 长什么样

```
┌──────────────────────────────┐
│  手机 App（WebView）          │
│  打开 https://<节点>.ts.net/go│  ← 出门走 Tailscale Funnel
│  或   http://<局域网IP>:4010/go│  ← 在家直连，快
└──────────────┬───────────────┘
               ▼
┌──────────────────────────────┐
│  网关代理  dsh-gateway-proxy.py │  127.0.0.1:4020
│  · 把 Host 改成 Funnel 域名      │
│  · 删掉 Origin / Sec-Fetch-Site  │
│  · 把登录 cookie 的 SameSite 改掉 │
│  · /go → 302 到当前 token 地址   │
│  · /sidu.apk → 发 APK           │
└──────────────┬───────────────┘
               ▼
┌──────────────────────────────┐
│  手机专用的 DSH Host（web）      │  127.0.0.1:4010
│  DSH_HOME = %USERPROFILE%\.dsh-phone
│  和桌面 DSH 共用同一个工作区      │
│  会话是独立的                   │
└──────────────┬───────────────┘
               ▼
        DeepSeek 模型 API
        工具：文件、终端、CUA（可以真的操作这台电脑）
```

要点：

- **App 本身没有聊天逻辑。** 它就是一个 WebView，加载 DSH 自带的 Web UI。所以会话列表、审批卡片、模型选择、文件预览这些全都原样能用。
- **手机专用的 DSH Host 和桌面 DSH 是两个进程**（`DSH_HOME` 不同）。它们可以共用同一个工作区，人设/记忆文件是同一份，但会话是分开的。
- **上下文、自动压缩、CUA** 都还是 DSH 的能力：手机这边用的也是 standard preset，模型和桌面可以各自选；`cordis.patch.yml` 里把 `ui-cua` 打开，agent 就有操作电脑的工具了。

## 目录

```
app/                     Android 源码（一个 Activity + WebView）
  AndroidManifest.xml
  res/…                 图标
  src/com/sidu/app/MainActivity.java
build.ps1               不用 Gradle 的打包脚本：aapt2 → javac → d8 → zipalign → apksigner
server/
  dsh-gateway-proxy.py   网关代理（上面说的那层，Python 3 标准库）
  lan-forward.py         局域网转发：手机 → <电脑IP>:4010 → 127.0.0.1:4020
  start-phone-server.ps1 一键起 Host / 代理 / 局域网转发 / Tailscale Funnel
  cordis.patch.example.yml 手机 Host 的 profile 配置示例
```

## 它是怎么工作的

### 1. 手机 App

`MainActivity` 里只有一个 `WebView`。启动时先看当前网络类型（`ConnectivityManager`）：

- 流量 → 直接用 `https://<你的节点>.ts.net/go`（Tailscale Funnel），不做局域网探测；
- Wi‑Fi → 如果上次走局域网成功过（`SharedPreferences` 里的 `lan_used`）就直接用
  `http://<LAN_HOST>:4010/go`；否则做一次 350ms 的 TCP 连接试探，连得上才走局域网；
- 局域网加载失败时自动回退到 Funnel 地址。

`/go` 这个固定入口会在服务端读 `login-url.txt`（当前有效的带 token 的登录地址）然后 302 过去。DSH 校验 token 后 `Set-Cookie` 再跳回主页面。所以 token 变了（Host 重启）不用重新打包 App。

其余的小细节：

- 开启 JS / DOM Storage / 第三方 cookie；
- Android 15+ 强制 edge-to-edge。代码里监听 `WindowInsets`，把状态栏和 **输入法（IME）** 的高度加到根布局的 padding 上——键盘弹起时 WebView 变矮，输入框就不会被挡住；
- 支持 WebView 的文件选择器（`onShowFileChooser`），这样 DSH 的附件按钮能用；
- 返回键先 `goBack()`，没有历史再退出；
- 图标是 DSH 的鲸鱼图标（从 DSH web 的 `icon-*.png` 取来，裁剪成各密度 mipmap）。

### 2. 网关代理为什么存在

DSH 的 Web Host 有自己的防跨站检查（Host / Origin / Sec-Fetch-Site 对不上就 403），并且登录 cookie 是 `SameSite=Strict`。

- 从手机 App（或从外部域名经 Funnel）打开时，浏览器会把请求当成跨站 → Strict cookie 不会被带上 → 又回到登录/配对页。
- 所以代理把发往 Host 的 `Host` 统一改成 Funnel 域名，删掉 `Origin` 和 `Sec-Fetch-Site` 两个头。

cookie 的方向：外网（HTTPS）→ `SameSite=None; Secure`；家里的 HTTP → `SameSite=Lax`（`Lax` 在顶层跳转时会带上，`Secure` 在 HTTP 上不能带）。这个改写只针对 DSH 下发的 `Set-Cookie` 头。

还有一个后来踩出来的坑：POST 请求体比一个 TCP 包大时，代理要等后端响应才开「客户端→后端」的转发线程，两边会互相等，最后 408。现在 `upstream.sendall(payload)` 后立刻起双向转发线程。手机上的「转圈发不出去」就是它。

### 3. Tailscale Funnel / 局域网

- 离家用的公网入口：`tailscale funnel --bg 4020` 把 `https://<节点>.ts.net/` 指向网关的 4020。手机装 Tailscale 客户端的话当然也可以，但我们在的这台手机上 App 会闪退，所以走「无需 VPN 的 Funnel」。
- 在家：`lan-forward.py` 监听 4010，把请求转到 127.0.0.1 的网关（**不是**直接给 Host，因为 Host 需要网关帮它处理跨站头和 cookie）。
- `login-url.txt` 里存的是完整的 `https://<节点>/?token=…`。`/go` 对局域网请求会把主机头换成局域网地址再拼 URL。

## 怎么搭

### 前置

- Windows 电脑，**已安装 DeepSeek Harness Desktop**（`$env:DSH_HOME` 默认的 `.dsh` 里有你的登录凭据）
- Python 3（只用到标准库）
- 可选：Tailscale（并已开启 Funnel；`tailscale funnel status` 看过是 on）
- 打包：JDK 21、Android SDK（build-tools 35.0.0 + platforms/android-35）。把 `JAVA_HOME` 和 `ANDROID_HOME` 设好就能跑 `build.ps1`。

### 1) 手机专用的 DSH Host

在 Windows 上：

```powershell
$phone = "$env:USERPROFILE\.dsh-phone"
New-Item -ItemType Directory -Force $phone | Out-Null
Copy-Item "$env:USERPROFILE\.dsh\.credentials.yaml" "$phone\.credentials.yaml"
Copy-Item "$env:USERPROFILE\.dsh\.anonymous-user-id" "$phone\.anonymous-user-id" -ErrorAction SilentlyContinue
```

然后给这个 home 建一个 `web` profile：照抄桌面 profile 的目录骨架

```
<phone>\profiles\web\cordis.yml       # 内容是 []
<phone>\profiles\web\package.json     # bundles: @deepseek-ai/dsh-base, @deepseek-ai/dsh-web-app
<phone>\profiles\web\pnpm-workspace.yaml
```

再把 `server/cordis.patch.example.yml` 复制成 `<phone>\profiles\web\cordis.patch.yml`。
里面把默认模型设成你的 `provider/model`，并把 `ui-cua` 打开（`enabled: true`, `blockSystemInput: false`）；这两项按你的需要改。

> 这个 host 用的是**独立的一份 credentials**。桌面 DSH 重新登录后，这边不会自动同步；要重新复制一次。

### 2) 起 Host + 网关 + Funnel

```powershell
.\server\start-phone-server.ps1 `
    -DshExe "C:\path\to\DeepSeek Harness.exe" `
    -DshEntry "C:\path\to\resources\app.asar\dsh\node_modules\@deepseek-ai\dsh\lib\bin.js"
```

脚本会：等 Tailscale 就绪 → 用 `ELECTRON_RUN_AS_NODE=1` + `bin.js --profile web --host 127.0.0.1 --port 4010 --trusted-host <节点> --trusted-host <局域网IP>:4010` 起 Host → 从 `host.log` 里扒出 token 地址写 `login-url.txt` → 起 `lan-forward.py` / `dsh-gateway-proxy.py` → `tailscale funnel --bg 4020`。

手动等价命令（想自己看日志的话）：

```powershell
$env:DSH_HOME="$env:USERPROFILE\.dsh-phone"; $env:ELECTRON_RUN_AS_NODE="1"
& "<...>\DeepSeek Harness.exe" "<...>\lib\bin.js" --profile web --no-open --host 127.0.0.1 --port 4010 --trusted-host <节点域名>

$env:DSH_PUBLIC_HOST="<节点域名>"
python server\dsh-gateway-proxy.py     # 127.0.0.1:4020
python server\lan-forward.py            # 0.0.0.0:4010 → 127.0.0.1:4020
tailscale funnel --bg 4020
```

Windows 防火墙要允许入站 TCP 4010（局域网）、以及 Tailscale 自己需要的 Funnel。

### 3) 改 App 里的地址并打包

编辑 `app/src/com/sidu/app/MainActivity.java` 顶部：

```java
private static final String ENTRY_URL = "https://YOUR-NODE.YOUR-TAILNET.ts.net/go";
private static final String LAN_URL = "http://192.168.1.100:4010/go";   // 电脑在家里的局域网 IP
```

然后：

```powershell
$env:JAVA_HOME="C:\path\to\jdk-21"
$env:ANDROID_HOME="C:\path\to\android-sdk"
.\build.ps1                 # 产物在 dist\sidu.apk
```

把 APK 传到手机安装即可。之后也可以直接用 https://<节点>/sidu.apk 下载（网关会把 `dist/sidu.apk` 发出去）。

## 已知限制

- 只在 DSH Desktop 0.3.0-rc.2 上验证；DSH 的 API / 页面结构变了，代理的改头规则可能要跟着改。
- 手机 WebView 第一次加载页面要等一会儿（网络慢时更久）。我们自己遇到过 WebView 加载不出来的情况，后来加了 `evaluateJavascript` 观察之后就好了，没有找到确切根因。
- 上下文窗口是模型的上限，消不掉；DSH 自带的 auto-compaction 会在接近阈值时把旧历史压成摘要。想让思渡「记得」，还是写进工作区的记忆文件比较稳。
- Tailscale Funnel 是公网地址，靠 DSH 的登录 token 挡着。别把 `login-url.txt`、cookie、日志往仓库里传。
- 这个仓库里没有 DSH 本身、没有你的工作区，也没有模型账号的 credentials。

## License

MIT。见 [LICENSE](LICENSE)。
