const APP_VERSION = "26.12.23";

let currentFileHandle = null;
let extraConfigState = null;
let hasLocalBackend = false;

const DEFAULT_PROCESSES = [
  "Antigravity.exe",
  "Antigravity IDE.exe",
  "Gemini.exe",
  "Claude.exe",
  "cowork-svc.exe",
  "language_server_windows_x64.exe",
  "language_server.exe",
  "node.exe",
  "agy.exe",
  "WhatsApp.Root.exe",
  "msedgewebview2.exe",
  "ChatGPT.exe",
  "codex.exe"
];

// 商店版 WhatsApp 无法投放代理文件，只能靠启动器在运行时注入
const WHATSAPP_PROCESSES = ['WhatsApp.Root.exe', 'msedgewebview2.exe'];

// 商店版 ChatGPT 同样是启动器注入：
// ChatGPT.exe 承载 Electron 的网络服务进程，codex.exe（Rust CLI）负责真正的 API 通信
const CHATGPT_PROCESSES = ['ChatGPT.exe', 'codex.exe'];

function showToast(msg) {
  const el = document.getElementById('toast');
  el.textContent = msg;
  el.classList.add('show');
  clearTimeout(showToast._timer);
  showToast._timer = setTimeout(() => el.classList.remove('show'), 2600);
}

function setMode(mode) {
  const isAdv = mode === 'advanced';
  document.body.classList.toggle('mode-advanced', isAdv);
  document.getElementById('btnSimple').classList.toggle('active', !isAdv);
  document.getElementById('btnAdvanced').classList.toggle('active', isAdv);
}

function applyPreset(type, host, port, presetId) {
  document.getElementById('proxyType').value = type;
  document.getElementById('proxyHost').value = host;
  document.getElementById('proxyPort').value = port;
  document.querySelectorAll('.preset-item').forEach(btn => {
    btn.classList.toggle('active', btn.id === presetId);
  });
  onFormChange();
}

function syncPresetHighlight() {
  const type = document.getElementById('proxyType').value;
  const host = document.getElementById('proxyHost').value.trim();
  const port = Number(document.getElementById('proxyPort').value);
  const map = {
    'socks5:127.0.0.1:10808': 'preset-v2ray-socks',
    'socks5:127.0.0.1:7890': 'preset-clash-socks',
    'http:127.0.0.1:10809': 'preset-v2ray-http',
    'http:127.0.0.1:7890': 'preset-clash-http'
  };
  const activeId = map[`${type}:${host}:${port}`] || '';
  document.querySelectorAll('.preset-item').forEach(btn => {
    btn.classList.toggle('active', btn.id === activeId);
  });
}

function onTargetCheckChange() {
  const lines = document.getElementById('targetProcesses').value
    .split(/\r?\n/)
    .map(s => s.trim())
    .filter(Boolean);
  const set = new Set(lines);

  const toggleProc = (checked, name) => {
    for (const item of Array.from(set)) {
      if (item.toLowerCase() === name.toLowerCase()) set.delete(item);
    }
    if (checked) set.add(name);
  };

  toggleProc(document.getElementById('chkGemini').checked, 'Gemini.exe');
  toggleProc(document.getElementById('chkAntigravity').checked, 'Antigravity.exe');
  toggleProc(document.getElementById('chkAntigravityIde').checked, 'Antigravity IDE.exe');

  // 商店应用：主程序与它的常驻子进程成对开关
  const claudeOn = document.getElementById('chkClaude').checked;
  toggleProc(claudeOn, 'Claude.exe');
  toggleProc(claudeOn, 'cowork-svc.exe');

  // 商店版 WhatsApp：宿主进程 + 承载网络栈的 WebView2 进程成对开关
  const whatsAppOn = document.getElementById('chkWhatsApp').checked;
  WHATSAPP_PROCESSES.forEach(p => toggleProc(whatsAppOn, p));

  // 商店版 ChatGPT：Electron 网络服务进程 + codex.exe 成对开关
  const chatgptOn = document.getElementById('chkChatGPT').checked;
  CHATGPT_PROCESSES.forEach(p => toggleProc(chatgptOn, p));

  ['language_server_windows_x64.exe', 'language_server.exe', 'node.exe', 'agy.exe'].forEach(p => {
    const exists = Array.from(set).some(x => x.toLowerCase() === p.toLowerCase());
    if (!exists) set.add(p);
  });

  // Unsloth Studio 走环境变量启动，不往 target_processes 里加进程名
  document.getElementById('unslothPathBox').style.display =
    document.getElementById('chkUnsloth').checked ? 'block' : 'none';

  document.getElementById('targetProcesses').value = Array.from(set).join('\n');
  onFormChange();
}

function syncCheckboxesFromProcessList(list) {
  const lower = new Set((list || []).map(s => String(s).toLowerCase()));
  document.getElementById('chkGemini').checked = lower.has('gemini.exe');
  document.getElementById('chkAntigravity').checked = lower.has('antigravity.exe');
  document.getElementById('chkAntigravityIde').checked = lower.has('antigravity ide.exe');
  document.getElementById('chkClaude').checked = lower.has('claude.exe');
  document.getElementById('chkWhatsApp').checked = lower.has('whatsapp.root.exe');
  document.getElementById('chkChatGPT').checked = lower.has('chatgpt.exe');
}

function buildConfigObject() {
  const type = document.getElementById('proxyType').value;
  const host = document.getElementById('proxyHost').value.trim() || '127.0.0.1';
  const port = Math.max(0, Math.min(65535, parseInt(document.getElementById('proxyPort').value, 10) || 10808));

  const allowedPortsRaw = document.getElementById('allowedPorts').value;
  const allowedPorts = allowedPortsRaw
    .split(/[,\s]+/)
    .map(s => parseInt(s.trim(), 10))
    .filter(n => Number.isInteger(n) && n >= 1 && n <= 65535);

  const procLines = document.getElementById('targetProcesses').value
    .split(/\r?\n/)
    .map(s => s.trim())
    .filter(Boolean);

  const base = extraConfigState ? JSON.parse(JSON.stringify(extraConfigState)) : {};

  const cfg = Object.assign({}, base, {
    _version: APP_VERSION,
    log_level: document.getElementById('logLevel').value,
    proxy: {
      host,
      port,
      type
    },
    fake_ip: {
      enabled: document.getElementById('fakeIpEnabled').value === 'true',
      cidr: document.getElementById('fakeIpCidr').value.trim() || '198.18.0.0/15'
    },
    timeout: {
      connect: parseInt(document.getElementById('connectTimeout').value, 10) || 5000,
      send: parseInt(document.getElementById('sendTimeout').value, 10) || 5000,
      recv: parseInt(document.getElementById('recvTimeout').value, 10) || 5000
    },
    proxy_rules: Object.assign({}, base.proxy_rules || {}, {
      allowed_ports: allowedPorts,
      dns_mode: document.getElementById('dnsMode').value,
      ipv6_mode: document.getElementById('ipv6Mode').value,
      udp_mode: document.getElementById('udpMode').value,
      udp_fallback: "block",
      routing: (base.proxy_rules && base.proxy_rules.routing) ? base.proxy_rules.routing : {
        enabled: true,
        priority_mode: "order",
        default_action: "proxy",
        use_default_private: true,
        rules: []
      }
    }),
    child_injection: true,
    child_injection_mode: "filtered",
    child_injection_exclude: [
      "GeminiCrashpadHandler.exe",
      "chrome_crashpad_handler.exe",
      "crashpad-handler.exe"
    ],
    target_processes: procLines.length ? procLines : DEFAULT_PROCESSES.slice(),
    whatsapp: Object.assign({}, base.whatsapp || {}, {
      enabled: document.getElementById('chkWhatsApp').checked,
      aumid: (base.whatsapp && base.whatsapp.aumid) || "5319275A.WhatsAppDesktop_cv1g1gvanyjgm!App",
      root_process: (base.whatsapp && base.whatsapp.root_process) || "WhatsApp.Root.exe",
      child_processes: (base.whatsapp && base.whatsapp.child_processes) ||
        (base.whatsapp && base.whatsapp.webview_process ? [base.whatsapp.webview_process] : null) ||
        ["msedgewebview2.exe"],
      watch_seconds: (base.whatsapp && base.whatsapp.watch_seconds) || 45,
      force_restart: base.whatsapp && base.whatsapp.force_restart !== undefined
        ? base.whatsapp.force_restart : true
    }),
    chatgpt: Object.assign({}, base.chatgpt || {}, {
      enabled: document.getElementById('chkChatGPT').checked,
      aumid: (base.chatgpt && base.chatgpt.aumid) || "OpenAI.Codex_2p2nqsd0c76g0!App",
      root_process: (base.chatgpt && base.chatgpt.root_process) || "ChatGPT.exe",
      child_processes: (base.chatgpt && base.chatgpt.child_processes) ||
        ["ChatGPT.exe", "codex.exe"],
      watch_seconds: (base.chatgpt && base.chatgpt.watch_seconds) || 45,
      force_restart: base.chatgpt && base.chatgpt.force_restart !== undefined
        ? base.chatgpt.force_restart : true
    }),
    unsloth: Object.assign({}, base.unsloth || {}, {
      enabled: document.getElementById('chkUnsloth').checked,
      exe_path: (document.getElementById('unslothExePath').value || '').trim(),
      no_proxy: (base.unsloth && base.unsloth.no_proxy) ||
        "127.0.0.1,localhost,::1,modelscope.cn,.modelscope.cn"
    }),
    traffic_logging: Boolean(base.traffic_logging),
    diagnostics: base.diagnostics || { agent_ip_probe: false },
    ui: {
      load_notify: document.getElementById('uiNotify').value
    },
    updates: base.updates || {
      enabled: false,
      check_delay_ms: 15000,
      timeout_ms: 5000,
      notify_once: true,
      allow_insecure_mirrors: true,
      mirrors: [
        "https://gh-proxy.org/",
        "https://hk.gh-proxy.org/",
        "https://cdn.gh-proxy.org/",
        "https://edgeone.gh-proxy.org/"
      ]
    }
  });

  return cfg;
}

function onFormChange() {
  syncPresetHighlight();
  const cfg = buildConfigObject();
  syncCheckboxesFromProcessList(cfg.target_processes);
  document.getElementById('summaryText').textContent = `${cfg.proxy.type}://${cfg.proxy.host}:${cfg.proxy.port}`;
  document.getElementById('jsonPreview').value = JSON.stringify(cfg, null, 2);
}

function applyConfigToForm(cfg) {
  extraConfigState = cfg;
  if (cfg.proxy) {
    document.getElementById('proxyType').value = (cfg.proxy.type || 'socks5').toLowerCase() === 'http' ? 'http' : 'socks5';
    document.getElementById('proxyHost').value = cfg.proxy.host || '127.0.0.1';
    document.getElementById('proxyPort').value = cfg.proxy.port ?? 10808;
  } else if (Array.isArray(cfg.proxies) && cfg.proxies.length > 0) {
    const p = cfg.proxies[0];
    document.getElementById('proxyType').value = (p.type || 'socks5').toLowerCase() === 'http' ? 'http' : 'socks5';
    document.getElementById('proxyHost').value = p.host || '127.0.0.1';
    document.getElementById('proxyPort').value = p.port ?? 10808;
  }
  if (cfg.log_level) {
    document.getElementById('logLevel').value = cfg.log_level;
  }
  if (cfg.ui && cfg.ui.load_notify) {
    document.getElementById('uiNotify').value = cfg.ui.load_notify;
  }
  if (cfg.fake_ip) {
    document.getElementById('fakeIpEnabled').value = cfg.fake_ip.enabled !== false ? 'true' : 'false';
    document.getElementById('fakeIpCidr').value = cfg.fake_ip.cidr || '198.18.0.0/15';
  }
  if (cfg.timeout) {
    document.getElementById('connectTimeout').value = cfg.timeout.connect || cfg.timeout.connect_ms || 5000;
    document.getElementById('sendTimeout').value = cfg.timeout.send || cfg.timeout.send_ms || 5000;
    document.getElementById('recvTimeout').value = cfg.timeout.recv || cfg.timeout.recv_ms || 5000;
  }
  if (cfg.proxy_rules) {
    if (Array.isArray(cfg.proxy_rules.allowed_ports)) {
      document.getElementById('allowedPorts').value = cfg.proxy_rules.allowed_ports.join(', ');
    }
    if (cfg.proxy_rules.dns_mode) document.getElementById('dnsMode').value = cfg.proxy_rules.dns_mode;
    if (cfg.proxy_rules.ipv6_mode) document.getElementById('ipv6Mode').value = cfg.proxy_rules.ipv6_mode;
    if (cfg.proxy_rules.udp_mode) document.getElementById('udpMode').value = cfg.proxy_rules.udp_mode;
  }
  const procs = Array.isArray(cfg.target_processes) && cfg.target_processes.length
    ? cfg.target_processes.slice()
    : DEFAULT_PROCESSES.slice();
  if (!procs.some(p => String(p).toLowerCase() === 'gemini.exe')) {
    procs.push('Gemini.exe');
  }
  // 配置里显式关闭了 WhatsApp 时，同步把它的进程从列表里摘掉
  if (cfg.whatsapp && cfg.whatsapp.enabled === false) {
    for (let i = procs.length - 1; i >= 0; i--) {
      const name = String(procs[i]).toLowerCase();
      if (WHATSAPP_PROCESSES.some(w => w.toLowerCase() === name)) procs.splice(i, 1);
    }
  }
  // 配置里显式关闭了 ChatGPT 时，同步把它的进程从列表里摘掉
  if (cfg.chatgpt && cfg.chatgpt.enabled === false) {
    for (let i = procs.length - 1; i >= 0; i--) {
      const name = String(procs[i]).toLowerCase();
      if (CHATGPT_PROCESSES.some(w => w.toLowerCase() === name)) procs.splice(i, 1);
    }
  }
  document.getElementById('targetProcesses').value = procs.join('\n');
  syncCheckboxesFromProcessList(procs);
  if (cfg.unsloth) {
    document.getElementById('chkUnsloth').checked = cfg.unsloth.enabled !== false;
    document.getElementById('unslothExePath').value = cfg.unsloth.exe_path || '';
  }
  document.getElementById('unslothPathBox').style.display =
    document.getElementById('chkUnsloth').checked ? 'block' : 'none';
  onFormChange();
}

function updateDetectedTargetsUI(targets) {
  if (!Array.isArray(targets)) return;
  const map = {
    gemini: { tag: 'tagGemini', sub: 'subGemini' },
    antigravity: { tag: 'tagAntigravity', sub: 'subAntigravity' },
    antigravity_ide: { tag: 'tagAntigravityIde', sub: 'subAntigravityIde' },
    claude: { tag: 'tagClaude', sub: 'subClaude' },
    whatsapp: { tag: 'tagWhatsApp', sub: 'subWhatsApp' },
    chatgpt: { tag: 'tagChatGPT', sub: 'subChatGPT' },
    unsloth: { tag: 'tagUnsloth', sub: 'subUnsloth' }
  };
  targets.forEach(t => {
    const ui = map[t.key];
    if (!ui) return;
    const tagEl = document.getElementById(ui.tag);
    const subEl = document.getElementById(ui.sub);
    if (t.found) {
      tagEl.textContent = t.installed
        ? (t.kind === 'launcher' || t.kind === 'env_launcher' ? '已配置启动器' : '已安装代理')
        : '已检测到软件';
      tagEl.classList.toggle('installed', Boolean(t.installed));
      subEl.textContent = t.directory;
      if (t.key === 'unsloth' && t.exe_path) {
        const pathInput = document.getElementById('unslothExePath');
        if (!pathInput.value.trim()) pathInput.value = t.exe_path;
      }
    } else if (t.path_missing) {
      tagEl.textContent = '请指定路径';
      tagEl.classList.remove('installed');
      subEl.textContent = '未自动检测到，请点击下方「选择路径」指定 unsloth-studio.exe';
      subEl.style.color = 'var(--danger, #d93025)';
    } else {
      tagEl.textContent = '本机未检测到';
      tagEl.classList.remove('installed');
    }
    // 登录回调端口被系统排除 → 登录必失败（os error 10013），与代理无关
    if (t.port_conflict) {
      const ports = (t.port_conflicts || []).join(', ');
      tagEl.textContent = '登录端口被占用';
      tagEl.classList.remove('installed');
      subEl.textContent = `端口 ${ports} 被系统排除，登录会失败（os error 10013）`;
      subEl.style.color = 'var(--danger, #d93025)';
    } else if (t.found) {
      subEl.style.color = '';
    }
  });
}

async function probeLocalBackend() {
  if (!location.protocol.startsWith('http')) return;
  try {
    const res = await fetch('/api/status', { cache: 'no-store' });
    if (!res.ok) return;
    const data = await res.json();
    hasLocalBackend = true;
    document.getElementById('localBridgeBadge').style.display = 'inline-block';
    document.getElementById('btnSaveAndInstall').style.display = 'inline-block';
    document.getElementById('btnSaveOnly').textContent = '直接保存 config.json';
    if (data.config) {
      applyConfigToForm(data.config);
    }
    if (data.targets) {
      updateDetectedTargetsUI(data.targets);
    }
  } catch (_) {}
}

const GITHUB_REPO = "hcllmsx/proxy-aiapp";
// 取数可走镜像，展示给用户的链接一律为 GitHub 官方地址
const UPDATE_SOURCES = [
  "https://gh-proxy.org/",
  "https://hk.gh-proxy.org/",
  ""
];

function compareVersions(a, b) {
  const pa = String(a).split('.').map(n => parseInt(n, 10) || 0);
  const pb = String(b).split('.').map(n => parseInt(n, 10) || 0);
  const len = Math.max(pa.length, pb.length);
  for (let i = 0; i < len; i++) {
    const x = pa[i] || 0;
    const y = pb[i] || 0;
    if (x !== y) return x > y ? 1 : -1;
  }
  return 0;
}

async function checkAppUpdate() {
  const apiUrl = `https://api.github.com/repos/${GITHUB_REPO}/releases/latest`;
  for (const prefix of UPDATE_SOURCES) {
    let data = null;
    try {
      const res = await fetch(prefix + apiUrl, { cache: 'no-store' });
      if (!res.ok) continue;
      data = await res.json();
    } catch (_) {
      continue;
    }
    const tag = String((data && data.tag_name) || '').replace(/^v/, '').trim();
    if (!/^\d+(\.\d+)+$/.test(tag)) continue;
    if (compareVersions(tag, APP_VERSION) <= 0) return;

    let url = String((data && data.html_url) || '');
    if (!/^https:\/\/github\.com\//.test(url)) {
      url = `https://github.com/${GITHUB_REPO}/releases`;
    }
    const box = document.getElementById('updateNotice');
    if (!box) return;
    box.textContent = `发现新版本 v${tag}：`;
    const link = document.createElement('a');
    link.href = url;
    link.target = '_blank';
    link.rel = 'noopener';
    link.textContent = '前往 Releases 查看';
    box.appendChild(link);
    box.style.display = 'block';
    return;
  }
}

async function openConfigFile() {
  if (hasLocalBackend) {
    try {
      const res = await fetch('/api/status', { cache: 'no-store' });
      if (res.ok) {
        const data = await res.json();
        if (data.config) {
          applyConfigToForm(data.config);
          showToast('已重新读取本地 config.json');
          return;
        }
      }
    } catch (_) {}
  }
  if (window.showOpenFilePicker) {
    try {
      const [handle] = await window.showOpenFilePicker({
        types: [{ description: 'JSON 配置文件', accept: { 'application/json': ['.json'] } }]
      });
      currentFileHandle = handle;
      const file = await handle.getFile();
      const text = await file.text();
      applyConfigToForm(JSON.parse(text));
      showToast('已读取: ' + file.name);
      return;
    } catch (e) {
      if (e && e.name === 'AbortError') return;
    }
  }
  document.getElementById('fileInput').click();
}

function onFileSelected(event) {
  const file = event.target.files && event.target.files[0];
  if (!file) return;
  const reader = new FileReader();
  reader.onload = () => {
    try {
      applyConfigToForm(JSON.parse(String(reader.result)));
      showToast('已读取: ' + file.name);
    } catch (err) {
      alert('解析 JSON 失败: ' + err.message);
    }
  };
  reader.readAsText(file, 'utf-8');
  event.target.value = '';
}

async function saveConfigFile() {
  const content = document.getElementById('jsonPreview').value + '\n';
  if (hasLocalBackend) {
    try {
      const res = await fetch('/api/save', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: content
      });
      const data = await res.json();
      if (data.ok) {
        showToast('已直接保存到本地 config.json（双击 install.bat 即可安装）');
        return;
      }
      alert('保存失败: ' + (data.error || '未知错误'));
      return;
    } catch (err) {
      alert('请求本地服务失败: ' + err.message);
      return;
    }
  }
  if (currentFileHandle && currentFileHandle.createWritable) {
    try {
      const writable = await currentFileHandle.createWritable();
      await writable.write(content);
      await writable.close();
      showToast('已直接保存至 config.json（双击 install.bat 即可安装）');
      return;
    } catch (_) {}
  }
  if (window.showSaveFilePicker) {
    try {
      const handle = await window.showSaveFilePicker({
        suggestedName: 'config.json',
        types: [{ description: 'JSON 配置文件', accept: { 'application/json': ['.json'] } }]
      });
      currentFileHandle = handle;
      const writable = await handle.createWritable();
      await writable.write(content);
      await writable.close();
      showToast('config.json 已保存（双击 install.bat 即可安装）');
      return;
    } catch (e) {
      if (e && e.name === 'AbortError') return;
    }
  }
  const blob = new Blob([content], { type: 'application/json;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = 'config.json';
  document.body.appendChild(a);
  a.click();
  a.remove();
  URL.revokeObjectURL(url);
  showToast('已保存 config.json');
}

async function pickUnslothPath() {
  const input = document.getElementById('unslothExePath');
  if (!hasLocalBackend) {
    showToast('请通过 install.bat 打开配置页后使用「选择路径」，或直接粘贴完整路径');
    input.focus();
    return;
  }
  try {
    const res = await fetch('/api/pick-path', { cache: 'no-store' });
    const data = await res.json();
    if (data.ok && data.path) {
      input.value = data.path;
      onFormChange();
      showToast('已选择: ' + data.path);
    } else if (!data.cancelled) {
      alert('路径选择失败：' + (data.error || '请手动粘贴完整路径'));
    }
  } catch (err) {
    alert('路径选择请求失败：' + err.message);
  }
}

async function saveAndInstall() {
  if (!hasLocalBackend) return;
  const cfg = buildConfigObject();
  if (cfg.unsloth && cfg.unsloth.enabled && !cfg.unsloth.exe_path) {
    alert('请先点击「选择路径」指定 Unsloth Studio 的 unsloth-studio.exe，再保存并安装。');
    document.getElementById('unslothExePath').focus();
    return;
  }
  const selectedKeys = [];
  if (document.getElementById('chkGemini').checked) selectedKeys.push('gemini');
  if (document.getElementById('chkAntigravity').checked) selectedKeys.push('antigravity');
  if (document.getElementById('chkAntigravityIde').checked) selectedKeys.push('antigravity_ide');
  if (document.getElementById('chkClaude').checked) selectedKeys.push('claude');
  if (document.getElementById('chkWhatsApp').checked) selectedKeys.push('whatsapp');
  if (document.getElementById('chkChatGPT').checked) selectedKeys.push('chatgpt');
  if (document.getElementById('chkUnsloth').checked) selectedKeys.push('unsloth');

  try {
    const res = await fetch('/api/install', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        config: cfg,
        targets: selectedKeys
      })
    });
    const data = await res.json();
    if (data.targets) {
      updateDetectedTargetsUI(data.targets);
    }
    if (data.ok) {
      showToast(data.message || '已保存并安装到勾选软件');
    } else {
      alert(data.message || '部分软件安装失败，请先关闭正在运行的目标软件后重试');
    }
  } catch (err) {
    alert('安装请求失败: ' + err.message);
  }
}

// 初始化默认进程列表与 JSON
document.getElementById('targetProcesses').value = DEFAULT_PROCESSES.join('\n');
onFormChange();
probeLocalBackend();
checkAppUpdate();
