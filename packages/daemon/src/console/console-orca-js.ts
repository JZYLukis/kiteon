/**
 * Standalone bilingual Orca pairing UI script fragment for the local
 * Kiteon Daemon management console.
 *
 * Security rules:
 * - One-click local connect calls `POST /api/orca/pair/local-cli` (strictly
 *   loopback-only, official `orca pair --mobile --address 127.0.0.1 --environment local --json`).
 * - Pasting an `orca://pair` code ONLY fills the input — it NEVER auto-submits.
 * - Zero inline `style="..."` attributes so strict CSP (`default-src 'self'`) passes cleanly.
 */
export const CONSOLE_ORCA_PAIRING_JS = String.raw`
(function() {
  var pendingOrcaPreview = null;
  var lastRenderedOrcaSig = null;
  var manualDetailsOpen = false;
  var localPairInFlight = false;
  var lastLocalOrcaErr = null; // { code: string, rawMsg: string }
  var activeWizardBusyCb = null;

  function orcaStrings(lang) {
    var zh = (lang || document.documentElement.lang) === "zh";
    return zh ? {
      cardTitle: "Orca 桌面桥接", cardTag: "桌面实时续接",
      cardDesc: "通过本机官方 Orca CLI 一键连接或已配对的 E2EE v2 WebSocket 接入 Orca 结构化会话（零私有文件、零端口扫描）。",
      urlLabel: "Orca WebSocket 端点（原地更新，无需重配对）", urlPlaceholder: "ws://127.0.0.1:6768",
      updateUrlBtn: "更新端点", endpointUpdatedOk: "已原地更新 Orca 端点。",
      title: "Orca 桌面桥接（E2EE v2）",
      desc: "仅通过官方 Orca E2EE v2 配对 WebSocket 接入结构化会话（零私有文件读取、零端口扫描）。粘贴配对码不会自动连接。",
      oneClickBtn: "一键连接本机 Orca", oneClickShortBtn: "一键连接", oneClickShortConnecting: "连接中…", oneClickManualBtn: "手动配对",
      oneClickConnecting: "正在连接本机 Orca…", oneClickOk: "已连接本机 Orca！",
      oneClickDesc: "点击即可通过本机官方 Orca CLI 自动完成 127.0.0.1 回环配对并热重载，无需手动复制粘贴。",
      manualSummary: "高级：手动粘贴配对码（连接远程或局域网 Orca）",
      pairHint: "在 Orca 桌面端 Settings > Mobile (local-only) 复制 orca://pair 配对码。",
      inputPlaceholder: "粘贴 orca://pair?code=... 或裸配对码",
      previewBtn: "预检配对码", emptyPairInput: "请先粘贴配对码。",
      confirmBtn: "确认信任并连接", cancelBtn: "取消", unpairBtn: "解除配对",
      insecureLabel: "允许非回环 ws:// 地址（Orca 仍启用 E2EE v2 与公钥钉扎）",
      pairedBadge: "已配对", unpairedBadge: "未配对",
      fingerprintLabel: "宿主机公钥指纹：", endpointLabel: "目标端点：", installIdLabel: "安装 ID：",
      scopeLabel: "作用域：", relayLabel: "中继：", relayYes: "已包含", relayNo: "无",
      changedWarn: "警告：宿主机公钥指纹与当前已配对设备不同！确认将替换现有信任绑定。",
      previewReady: "请核对端点与指纹后点击确认。",
      pairedOk: "已成功配对并热重载 Orca 桥接。", unpairedOk: "已解除 Orca 配对。",
      pasteNotice: "已粘贴配对码。请点击「预检配对码」查看指纹，不会自动连接。",
      discTitle: "Orca 桌面桥接",
      discDesc: "支持本机官方 CLI 一键连接（仅 127.0.0.1 回环，零端口扫描、零私有文件读取）。",
      discGuideUnpaired: "点击「一键连接」自动配对并启用，或点击「手动配对」粘贴 orca://pair 配对码。",
      discGuidePaired: "已配对，可直接启用或在下方 Orca 卡片管理端点。",
      discOpenBtn: "手动配对", discUseBtn: "启用 Orca",
      wizOrcaPaired: "已配对 · 可直连", wizOrcaPairCode: "支持一键连接",
      wizOrcaHint: "选中后可点击「一键连接本机 Orca」直达手机扫码（零端口扫描），也支持展开手动粘贴配对码。",
      wizManualFallback: "手动粘贴配对码（远程或未安装 CLI 时使用）",
      wizOpenManualLink: "在高级控制台打开手动配对面板",
      errCliNotFound: "未检测到本机 Orca CLI：请确认已安装 Orca 桌面端并将其 CLI 加入 PATH，或展开下方手动粘贴配对码。",
      errLocalUnavail: "无法连接本机 Orca：请确认已打开 Orca 桌面端并开启本地配对，或展开下方手动粘贴配对码。",
      errNonLoopback: "本机 CLI 返回了非回环地址，已拒绝自动信任。请展开下方手动粘贴配对码并核对指纹。",
      errInProgress: "已有 Orca 配对操作正在进行中，请稍候重试。"
    } : {
      cardTitle: "Orca Desktop Bridge", cardTag: "Live Desktop Continuity",
      cardDesc: "Connects with one click via the official local Orca CLI or paired E2EE v2 WebSocket (zero private files, zero port scans).",
      urlLabel: "Orca WebSocket Endpoint (in-place update, no re-pair)", urlPlaceholder: "ws://127.0.0.1:6768",
      updateUrlBtn: "Update Endpoint", endpointUpdatedOk: "Orca endpoint updated in place.",
      title: "Orca Desktop Bridge (E2EE v2)",
      desc: "Connects to structured Orca sessions over paired E2EE v2 WebSocket (zero private files, zero port scans). Pasting never auto-connects.",
      oneClickBtn: "One-Click Connect Local Orca", oneClickShortBtn: "Connect", oneClickShortConnecting: "Connecting…", oneClickManualBtn: "Manual Pair",
      oneClickConnecting: "Connecting to local Orca…", oneClickOk: "Connected to local Orca!",
      oneClickDesc: "Automatically pairs over 127.0.0.1 loopback via the official local Orca CLI and hot-reloads — no copy/paste needed.",
      manualSummary: "Advanced: Manual pairing code (for remote or LAN Orca)",
      pairHint: "Copy the orca://pair code from Settings > Mobile (local-only) in the Orca desktop app.",
      inputPlaceholder: "Paste orca://pair?code=... or raw pairing code",
      previewBtn: "Preview Pairing Code", emptyPairInput: "Please paste a pairing code first.",
      confirmBtn: "Confirm Trust & Connect", cancelBtn: "Cancel", unpairBtn: "Unpair Orca",
      insecureLabel: "Allow non-loopback plaintext endpoint/relay (Orca still enforces E2EE v2 + pinned key)",
      pairedBadge: "Paired", unpairedBadge: "Unpaired",
      fingerprintLabel: "Host key fingerprint: ", endpointLabel: "Endpoint: ", installIdLabel: "Installation ID: ",
      scopeLabel: "Scope: ", relayLabel: "Relay: ", relayYes: "Included", relayNo: "None",
      changedWarn: "Warning: host key fingerprint differs from the currently paired Orca host!",
      previewReady: "Verify the endpoint and fingerprint, then click Confirm.",
      pairedOk: "Orca paired and hot-reloaded successfully.", unpairedOk: "Orca unpaired.",
      pasteNotice: "Pairing code pasted. Click Preview Pairing Code to inspect the fingerprint.",
      discTitle: "Orca Desktop Bridge",
      discDesc: "Supports one-click local CLI pairing (127.0.0.1 loopback only, zero port scans, zero private file reads).",
      discGuideUnpaired: "Click Connect to pair and enable automatically, or Manual Pair to paste an orca://pair code.",
      discGuidePaired: "Paired and ready. Enable it below or manage its endpoint in the Orca card.",
      discOpenBtn: "Manual Pair", discUseBtn: "Use Orca",
      wizOrcaPaired: "Paired · Ready", wizOrcaPairCode: "One-click ready",
      wizOrcaHint: "Click One-Click Connect Local Orca below to jump straight to QR pairing (zero port scans), or expand manual paste.",
      wizManualFallback: "Paste a pairing code manually (remote or no CLI)",
      wizOpenManualLink: "Open manual pairing in Advanced Console",
      errCliNotFound: "Local Orca CLI was not detected: install Orca Desktop with its CLI on PATH, or expand manual pairing below.",
      errLocalUnavail: "Unable to connect to local Orca: start Orca Desktop and enable local pairing, or expand manual pairing below.",
      errNonLoopback: "Local CLI returned a non-loopback endpoint. Automatic trust was refused; use manual pairing below to verify the fingerprint.",
      errInProgress: "Another Orca pairing operation is already in progress. Please wait and retry."
    };
  }

  function extractErrorDetail(msg) {
    var text = String(msg || "");
    var idx = text.indexOf(": ");
    if (idx === -1) return "";
    return text.slice(idx + 2).trim().slice(0, 220);
  }

  function translateOrcaError(msg, lang, code) {
    var text = String(msg || "");
    var s = orcaStrings(lang);
    if (code === "ORCA_CLI_NOT_FOUND") return s.errCliNotFound;
    if (code === "ORCA_PAIR_NON_LOOPBACK") return s.errNonLoopback;
    if (code === "ORCA_PAIR_IN_PROGRESS") return s.errInProgress;
    if (code === "ORCA_LOCAL_UNAVAILABLE") {
      var detail = extractErrorDetail(text);
      return detail ? s.errLocalUnavail + " (" + detail + ")" : s.errLocalUnavail;
    }
    if ((lang || document.documentElement.lang) !== "zh") return text;
    if (/orca:\/\/pair|pairing input/i.test(text)) return "配对码格式无效，请粘贴完整的 orca://pair?code=... 链接或配对码。";
    if (/canonical base64url|base64/i.test(text)) return "配对码编码损坏或不完整，请重新复制。";
    if (/expired/i.test(text)) return "配对码或预览已过期，请重新获取并预检。";
    if (/allowInsecureRemote|non-loopback plaintext/i.test(text)) return "非本机明文 ws:// 地址需要勾选「允许非回环 ws:// 地址」确认。";
    if (/must use ws:\/\/ or wss:\/\//i.test(text)) return "端点地址必须以 ws:// 或 wss:// 开头。";
    if (/failed health verification/i.test(text)) return "新端点连接校验失败（已回滚保留原配置）：" + text.replace(/^.*failed health verification:\s*/i, "");
    if (/fingerprint mismatch/i.test(text)) return "宿主机公钥指纹不匹配，已拒绝连接。";
    return text;
  }

  function getCachedErrText(lang) {
    if (!lastLocalOrcaErr) return "";
    return translateOrcaError(lastLocalOrcaErr.rawMsg, lang, lastLocalOrcaErr.code);
  }

  function setOrcaFeedback(el, msg, kind) {
    if (!el) return;
    el.textContent = msg || "";
    el.className = kind === "ok"
      ? "small orca-mt-4 orca-feedback-ok"
      : kind === "error"
        ? "small orca-mt-4 orca-feedback-err"
        : "small orca-mt-4";
  }

  function writeLiveLocalFeedback(msg, kind) {
    setOrcaFeedback(document.getElementById("wiz-orca-feedback"), msg, kind);
    setOrcaFeedback(document.getElementById("orca-local-feedback"), msg, kind);
    if (kind === "ok") {
      setOrcaFeedback(document.getElementById("orca-status-feedback"), msg, "ok");
    }
  }

  function syncLocalPairButtons(lang) {
    var s = orcaStrings(lang || document.documentElement.lang || "en");
    var ids = ["btn-orca-local-connect", "btn-wiz-orca-connect"];
    ids.forEach(function(id) {
      var btn = document.getElementById(id);
      if (!btn) return;
      btn.disabled = localPairInFlight;
      btn.textContent = localPairInFlight ? s.oneClickConnecting : s.oneClickBtn;
    });
    var discBtn = document.getElementById("btn-disc-orca-local");
    if (discBtn) {
      discBtn.disabled = localPairInFlight;
      discBtn.textContent = localPairInFlight ? s.oneClickShortConnecting : s.oneClickShortBtn;
    }
    var wizNext = document.getElementById("btn-wiz-next-2");
    if (wizNext && localPairInFlight) wizNext.disabled = true;
  }

  function parseJsonSafe(r) {
    return r.text().then(function(text) {
      if (!text) return { ok: false, error: "Empty response (HTTP " + r.status + ")" };
      try { return JSON.parse(text); } catch (e) {
        return { ok: false, error: "Unexpected response (HTTP " + r.status + "): " + text.slice(0, 120) };
      }
    });
  }

  function escapeHtml(str) {
    return String(str)
      .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;").replace(/'/g, "&#39;");
  }

  function connectLocalOrca(mode, opts) {
    var options = opts || {};
    var getLang = function() { return document.documentElement.lang || options.lang || "en"; };
    var s = orcaStrings(getLang());
    if (localPairInFlight) {
      var busyMsg = s.errInProgress;
      writeLiveLocalFeedback(busyMsg, "info");
      return Promise.resolve({ ok: false, code: "ORCA_PAIR_IN_PROGRESS", error: busyMsg });
    }
    localPairInFlight = true;
    lastLocalOrcaErr = null;
    syncLocalPairButtons(getLang());
    writeLiveLocalFeedback(s.oneClickConnecting, "info");
    if (typeof options.onBusyChange === "function") options.onBusyChange(true);
    else if (typeof activeWizardBusyCb === "function") activeWizardBusyCb(true);
    if (options.onStart) options.onStart(s.oneClickConnecting);

    return fetch("/api/orca/pair/local-cli", {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ mode: mode === "replace" ? "replace" : "merge" })
    })
      .then(parseJsonSafe)
      .then(function(data) {
        localPairInFlight = false;
        var curLang = getLang();
        var curS = orcaStrings(curLang);
        if (!data.ok) {
          lastLocalOrcaErr = { code: data.code || "", rawMsg: data.error || "Connect failed" };
          var errMsg = getCachedErrText(curLang);
          if (typeof options.onBusyChange === "function") options.onBusyChange(false);
          else if (typeof activeWizardBusyCb === "function") activeWizardBusyCb(false);
          syncLocalPairButtons(curLang);
          writeLiveLocalFeedback(errMsg, "error");
          if (options.onError) options.onError(errMsg, data.code);
          return { ok: false, error: errMsg, code: data.code };
        }
        lastLocalOrcaErr = null;
        pendingOrcaPreview = null;
        lastRenderedOrcaSig = null;
        manualDetailsOpen = false;
        if (typeof options.onBusyChange === "function") options.onBusyChange(false);
        else if (typeof activeWizardBusyCb === "function") activeWizardBusyCb(false);
        if (data.status && window.kiteonSyncExternalStatus) {
          window.kiteonSyncExternalStatus(data.status);
        }
        renderOrcaPanel(data.status || { orcaPairing: { paired: true, endpoint: data.endpoint, hostKeyFingerprint: data.fingerprint } }, curLang, { force: true });
        syncLocalPairButtons(curLang);
        writeLiveLocalFeedback(curS.oneClickOk, "ok");
        if (options.onSuccess) options.onSuccess(data, curS.oneClickOk);
        return { ok: true, data: data, message: curS.oneClickOk };
      })
      .catch(function(err) {
        localPairInFlight = false;
        var curLang = getLang();
        lastLocalOrcaErr = { code: "", rawMsg: err && err.message ? err.message : String(err) };
        var errMsg = getCachedErrText(curLang);
        if (typeof options.onBusyChange === "function") options.onBusyChange(false);
        else if (typeof activeWizardBusyCb === "function") activeWizardBusyCb(false);
        syncLocalPairButtons(curLang);
        writeLiveLocalFeedback(errMsg, "error");
        if (options.onError) options.onError(errMsg);
        return { ok: false, error: errMsg };
      });
  }

  function openManualPanel() {
    manualDetailsOpen = true;
    var details = document.getElementById("orca-manual-details");
    if (details) details.open = true;
    var panel = document.getElementById("orca-pairing-panel");
    if (panel && panel.scrollIntoView) panel.scrollIntoView({ behavior: "smooth", block: "center" });
    var input = document.getElementById("orca-pair-input");
    if (input && input.focus) input.focus();
  }

  function renderOrcaPanel(status, lang, opts) {
    var host = document.getElementById("orca-pairing-panel");
    if (!host) return;
    var effectiveLang = lang || document.documentElement.lang || "en";
    var s = orcaStrings(effectiveLang);
    var p = (status && status.orcaPairing) || { paired: false };
    var orcaCfg = (status && status.config && status.config.orca) || {};
    var currentUrl = orcaCfg.url || p.endpoint || "";
    var allowInsecureCfg = Boolean(orcaCfg.allowInsecureRemote);
    var force = Boolean(opts && opts.force);
    var errSig = lastLocalOrcaErr ? lastLocalOrcaErr.code + ":" + lastLocalOrcaErr.rawMsg : "";
    var nextSig = JSON.stringify([effectiveLang, Boolean(p.paired), p.hostKeyFingerprint || "", currentUrl, allowInsecureCfg, Boolean(pendingOrcaPreview), manualDetailsOpen, localPairInFlight, errSig]);
    if (!force && host.firstChild && lastRenderedOrcaSig === nextSig) return;
    var active = document.activeElement;
    var existingPairInput = document.getElementById("orca-pair-input");
    var existingUrlInput = document.getElementById("orca-url-input");
    var hasDirtyInput =
      Boolean(pendingOrcaPreview) ||
      Boolean(active && host.contains(active) && (active.tagName === "INPUT" || active.tagName === "TEXTAREA")) ||
      Boolean(existingPairInput && existingPairInput.value.trim().length > 0) ||
      Boolean(existingUrlInput && existingUrlInput.value.trim() !== currentUrl);
    if (!force && host.firstChild && hasDirtyInput) return;
    lastRenderedOrcaSig = nextSig;

    var badgeText = p.paired ? s.pairedBadge : s.unpairedBadge;
    var badgeCls = p.paired ? "pill pill-ok" : "pill";
    var shouldOpenManual = manualDetailsOpen || Boolean(pendingOrcaPreview);
    var oneClickHtml = !p.paired
      ? '<div class="orca-local-box"><div class="small">' + s.oneClickDesc + '</div>' +
        '<div class="orca-row"><button class="btn btn-primary" id="btn-orca-local-connect" type="button"' + (localPairInFlight ? ' disabled' : '') + '>' + (localPairInFlight ? s.oneClickConnecting : s.oneClickBtn) + '</button></div>' +
        '<div class="small orca-mt-4" id="orca-local-feedback"></div></div>'
      : "";
    var endpointHtml = p.paired
      ? '<div class="field orca-mt-6"><label for="orca-url-input">' + s.urlLabel + '</label>' +
        '<div class="orca-row">' +
        '<input class="input mono" id="orca-url-input" type="text" autocomplete="off" value="' + escapeHtml(currentUrl) + '" placeholder="' + s.urlPlaceholder + '" />' +
        '<button class="btn btn-sm" id="btn-orca-update-endpoint" type="button">' + s.updateUrlBtn + '</button>' +
        '<button class="btn btn-sm" id="btn-orca-unpair" type="button">' + s.unpairBtn + '</button>' +
        '</div><label class="checkbox-row orca-mt-4"><input type="checkbox" id="orca-allow-insecure-check"' + (allowInsecureCfg ? ' checked' : '') + ' /> <span>' + s.insecureLabel + '</span></label></div>'
      : "";
    var summaryHtml = p.paired
      ? '<div class="small mono orca-mt-4">' + s.endpointLabel + escapeHtml(currentUrl) +
        ' &middot; ' + s.fingerprintLabel + '<strong>' + escapeHtml(p.hostKeyFingerprint || "") + '</strong>' +
        ' &middot; ' + escapeHtml(p.authKind || "") + '</div>'
      : "";
    var previewHtml = "";
    if (pendingOrcaPreview) {
      var warn = pendingOrcaPreview.existingHostKeyChanged ? '<div class="small orca-warn">' + s.changedWarn + '</div>' : "";
      var insecureBox = pendingOrcaPreview.requiresInsecureRemoteConfirm
        ? '<label class="checkbox-row orca-mt-6"><input type="checkbox" id="orca-insecure-confirm" /> <span>' + s.insecureLabel + '</span></label>'
        : "";
      var metaParts = [];
      if (pendingOrcaPreview.installationIdPrefix) metaParts.push(s.installIdLabel + escapeHtml(pendingOrcaPreview.installationIdPrefix));
      if (pendingOrcaPreview.scope) metaParts.push(s.scopeLabel + escapeHtml(pendingOrcaPreview.scope));
      metaParts.push(s.relayLabel + (pendingOrcaPreview.hasRelay ? s.relayYes : s.relayNo));
      previewHtml =
        '<div class="orca-preview-box">' +
        '<div class="small mono">' + s.endpointLabel + escapeHtml(pendingOrcaPreview.endpoint) + ' (' + escapeHtml(pendingOrcaPreview.endpointKind) + ')</div>' +
        '<div class="small mono orca-mt-4">' + s.fingerprintLabel + '<strong class="orca-fingerprint">' + escapeHtml(pendingOrcaPreview.hostKeyFingerprint) + '</strong></div>' +
        '<div class="small mono orca-mt-4">' + metaParts.join(' &middot; ') + '</div>' +
        warn + insecureBox +
        '<div class="orca-row"><button class="btn btn-primary btn-sm" id="btn-orca-confirm" type="button">' + s.confirmBtn + '</button>' +
        '<button class="btn btn-sm" id="btn-orca-cancel" type="button">' + s.cancelBtn + '</button></div></div>';
    }
    host.innerHTML =
      '<div class="field orca-panel-wrap">' +
      '<div class="orca-panel-header"><strong>' + s.title + '</strong><span class="' + badgeCls + '">' + badgeText + '</span></div>' +
      '<div class="small orca-mt-4">' + s.desc + '</div>' +
      oneClickHtml + summaryHtml + endpointHtml +
      '<details class="wiz-details orca-mt-6" id="orca-manual-details"' + (shouldOpenManual ? ' open' : '') + '>' +
      '<summary class="orca-manual-summary">' + s.manualSummary + '</summary>' +
      '<div class="small orca-hint orca-mt-6">' + s.pairHint + '</div>' +
      '<div class="orca-row"><input class="input mono" id="orca-pair-input" type="password" autocomplete="off" placeholder="' + s.inputPlaceholder + '" />' +
      '<button class="btn btn-sm" id="btn-orca-preview" type="button">' + s.previewBtn + '</button></div>' +
      '<div class="small orca-mt-4" id="orca-pair-feedback"></div>' + previewHtml + '</details>' +
      (p.paired ? '<div class="small orca-mt-4" id="orca-status-feedback"></div>' : '') + '</div>';

    var manualDetails = document.getElementById("orca-manual-details");
    if (manualDetails) {
      manualDetails.addEventListener("toggle", function() { manualDetailsOpen = Boolean(manualDetails.open); });
    }
    var localBtn = document.getElementById("btn-orca-local-connect");
    var localFeedback = document.getElementById("orca-local-feedback");
    if (localFeedback) {
      if (localPairInFlight) setOrcaFeedback(localFeedback, s.oneClickConnecting, "info");
      else if (lastLocalOrcaErr) setOrcaFeedback(localFeedback, getCachedErrText(effectiveLang), "error");
    }
    if (localBtn) {
      localBtn.addEventListener("click", function() {
        connectLocalOrca("merge", { lang: effectiveLang });
      });
    }
    var inputEl = document.getElementById("orca-pair-input");
    var feedbackEl = document.getElementById("orca-pair-feedback");
    var statusFeedbackEl = document.getElementById("orca-status-feedback");
    if (inputEl && feedbackEl) {
      inputEl.addEventListener("paste", function() { setOrcaFeedback(feedbackEl, s.pasteNotice, "info"); });
    }
    var prevBtn = document.getElementById("btn-orca-preview");
    if (prevBtn) {
      prevBtn.addEventListener("click", function() {
        var val = inputEl ? inputEl.value.trim() : "";
        if (!val) { setOrcaFeedback(feedbackEl, s.emptyPairInput, "error"); return; }
        fetch("/api/orca/pair/preview", {
          method: "POST", credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ pairingInput: val })
        })
          .then(parseJsonSafe)
          .then(function(data) {
            if (!data.ok) { setOrcaFeedback(feedbackEl, translateOrcaError(data.error || "Preview failed", effectiveLang), "error"); return; }
            manualDetailsOpen = true;
            pendingOrcaPreview = data.preview;
            renderOrcaPanel(status, effectiveLang, { force: true });
            setOrcaFeedback(document.getElementById("orca-pair-feedback"), s.previewReady, "info");
          })
          .catch(function(err) { setOrcaFeedback(feedbackEl, String(err), "error"); });
      });
    }
    var confirmBtn = document.getElementById("btn-orca-confirm");
    if (confirmBtn && pendingOrcaPreview) {
      confirmBtn.addEventListener("click", function() {
        var cancelBtnEl = document.getElementById("btn-orca-cancel");
        var insecureCheck = document.getElementById("orca-insecure-confirm");
        confirmBtn.disabled = true;
        if (cancelBtnEl) cancelBtnEl.disabled = true;
        fetch("/api/orca/pair/confirm", {
          method: "POST", credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            previewToken: pendingOrcaPreview.previewToken,
            expectedFingerprint: pendingOrcaPreview.hostKeyFingerprint,
            allowInsecureRemote: Boolean(insecureCheck && insecureCheck.checked)
          })
        })
          .then(parseJsonSafe)
          .then(function(data) {
            if (!data.ok) {
              var msg = translateOrcaError(data.error || "Confirm failed", effectiveLang, data.code);
              if (data.previewConsumed !== false) {
                pendingOrcaPreview = null;
                renderOrcaPanel(status, effectiveLang, { force: true });
              } else {
                confirmBtn.disabled = false;
                if (cancelBtnEl) cancelBtnEl.disabled = false;
              }
              setOrcaFeedback(document.getElementById("orca-pair-feedback"), msg, "error");
              return;
            }
            pendingOrcaPreview = null;
            manualDetailsOpen = false;
            lastLocalOrcaErr = null;
            lastRenderedOrcaSig = null;
            if (data.status && window.kiteonSyncExternalStatus) window.kiteonSyncExternalStatus(data.status);
            renderOrcaPanel(data.status || status, effectiveLang, { force: true });
            setOrcaFeedback(document.getElementById("orca-status-feedback") || document.getElementById("orca-pair-feedback"), s.pairedOk, "ok");
          })
          .catch(function(err) {
            pendingOrcaPreview = null;
            renderOrcaPanel(status, effectiveLang, { force: true });
            setOrcaFeedback(document.getElementById("orca-pair-feedback"), String(err), "error");
          });
      });
    }
    var cancelBtn = document.getElementById("btn-orca-cancel");
    if (cancelBtn) {
      cancelBtn.addEventListener("click", function() {
        pendingOrcaPreview = null;
        renderOrcaPanel(status, effectiveLang, { force: true });
      });
    }
    var updateUrlBtn = document.getElementById("btn-orca-update-endpoint");
    if (updateUrlBtn) {
      updateUrlBtn.addEventListener("click", function() {
        var patch = readOrcaPatchRaw();
        if (!patch) return;
        var urlInput = document.getElementById("orca-url-input");
        var insecureInput = document.getElementById("orca-allow-insecure-check");
        updateUrlBtn.disabled = true;
        fetch("/api/config", {
          method: "POST", credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ orca: patch })
        })
          .then(parseJsonSafe)
          .then(function(data) {
            updateUrlBtn.disabled = false;
            if (!data.ok) {
              if (urlInput) urlInput.value = currentUrl;
              if (insecureInput) insecureInput.checked = allowInsecureCfg;
              setOrcaFeedback(statusFeedbackEl || document.getElementById("orca-pair-feedback"), translateOrcaError(data.error || "Update failed", effectiveLang), "error");
              return;
            }
            lastRenderedOrcaSig = null;
            if (data.status && window.kiteonSyncExternalStatus) {
              window.kiteonSyncExternalStatus(data.status, { preserveDraft: true });
            } else {
              renderOrcaPanel(data.status || status, effectiveLang, { force: true });
            }
            setOrcaFeedback(document.getElementById("orca-status-feedback") || document.getElementById("orca-pair-feedback"), s.endpointUpdatedOk, "ok");
          })
          .catch(function(err) {
            updateUrlBtn.disabled = false;
            if (urlInput) urlInput.value = currentUrl;
            if (insecureInput) insecureInput.checked = allowInsecureCfg;
            setOrcaFeedback(statusFeedbackEl || document.getElementById("orca-pair-feedback"), String(err), "error");
          });
      });
    }
    var unpairBtn = document.getElementById("btn-orca-unpair");
    if (unpairBtn) {
      unpairBtn.addEventListener("click", function() {
        fetch("/api/orca/unpair", {
          method: "POST", credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({})
        })
          .then(parseJsonSafe)
          .then(function(data) {
            if (!data.ok) {
              setOrcaFeedback(statusFeedbackEl || document.getElementById("orca-pair-feedback"), translateOrcaError(data.error || "Unpair failed", effectiveLang), "error");
              return;
            }
            pendingOrcaPreview = null;
            manualDetailsOpen = false;
            lastLocalOrcaErr = null;
            lastRenderedOrcaSig = null;
            if (data.status && window.kiteonSyncExternalStatus) window.kiteonSyncExternalStatus(data.status);
            renderOrcaPanel(data.status || { orcaPairing: { paired: false } }, effectiveLang, { force: true });
            setOrcaFeedback(document.getElementById("orca-local-feedback") || document.getElementById("orca-pair-feedback"), s.unpairedOk, "ok");
          })
          .catch(function(err) { setOrcaFeedback(statusFeedbackEl || document.getElementById("orca-pair-feedback"), String(err), "error"); });
      });
    }
  }

  function syncOrcaCardLang(lang) {
    var s = orcaStrings(lang || document.documentElement.lang || "en");
    var t = document.getElementById("t-choice-orca-title");
    var tag = document.getElementById("t-choice-orca-tag");
    var d = document.getElementById("t-choice-orca-desc");
    if (t) t.textContent = s.cardTitle;
    if (tag) tag.textContent = s.cardTag;
    if (d) d.textContent = s.cardDesc;
  }

  function readOrcaPatchRaw() {
    var urlEl = document.getElementById("orca-url-input");
    if (!urlEl) return undefined;
    var insecureEl = document.getElementById("orca-allow-insecure-check");
    var raw = urlEl.value.trim();
    return { url: raw ? raw : null, allowInsecureRemote: Boolean(insecureEl && insecureEl.checked) };
  }

  function readOrcaPatch() {
    var orcaCard = document.getElementById("choice-orca");
    if (orcaCard && !orcaCard.classList.contains("selected") && orcaCard.getAttribute("aria-pressed") !== "true") {
      return undefined;
    }
    return readOrcaPatchRaw();
  }

  function makeEl(tag, cls, text, id) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text !== undefined) n.textContent = text;
    if (id) n.id = id;
    return n;
  }

  function buildOrcaDiscoveryRow(orcaInfo, lang, onAction) {
    var s = orcaStrings(lang || document.documentElement.lang || "en");
    var paired = Boolean(orcaInfo && orcaInfo.paired);
    var row = makeEl("div", "list-item row-between");
    var left = makeEl("div");
    var head = makeEl("div", "row");
    head.appendChild(makeEl("strong", "", s.discTitle));
    head.appendChild(makeEl("span", paired ? "pill pill-ok" : "pill pill-info", paired ? s.pairedBadge : s.unpairedBadge));
    left.appendChild(head);
    left.appendChild(makeEl("div", "small", s.discDesc + " " + (paired ? s.discGuidePaired : s.discGuideUnpaired)));
    var actions = makeEl("div", "orca-disc-actions");
    if (paired) {
      var useBtn = makeEl("button", "btn btn-sm btn-primary", s.discUseBtn);
      useBtn.type = "button";
      useBtn.addEventListener("click", function() { if (typeof onAction === "function") onAction(true, "use"); });
      actions.appendChild(useBtn);
    } else {
      var quickBtn = makeEl("button", "btn btn-sm btn-primary", localPairInFlight ? s.oneClickShortConnecting : s.oneClickShortBtn, "btn-disc-orca-local");
      quickBtn.type = "button";
      quickBtn.disabled = localPairInFlight;
      quickBtn.addEventListener("click", function() { if (typeof onAction === "function") onAction(false, "local", quickBtn); });
      var manualBtn = makeEl("button", "btn btn-sm", s.oneClickManualBtn, "btn-disc-orca-manual");
      manualBtn.type = "button";
      manualBtn.addEventListener("click", function() { if (typeof onAction === "function") onAction(false, "manual"); });
      actions.appendChild(quickBtn);
      actions.appendChild(manualBtn);
    }
    row.appendChild(left);
    row.appendChild(actions);
    return row;
  }

  function buildOrcaWizardInlineBox(opts) {
    var options = opts || {};
    var effectiveLang = options.lang || document.documentElement.lang || "en";
    var s = orcaStrings(effectiveLang);
    activeWizardBusyCb = typeof options.onBusyChange === "function" ? options.onBusyChange : null;
    var box = makeEl("div", "orca-local-box orca-mt-6", undefined, "wiz-orca-inline-box");
    box.appendChild(makeEl("div", "small", s.oneClickDesc));
    var btnRow = makeEl("div", "orca-row");
    var connectBtn = makeEl("button", "btn btn-primary", localPairInFlight ? s.oneClickConnecting : s.oneClickBtn, "btn-wiz-orca-connect");
    connectBtn.type = "button";
    connectBtn.disabled = localPairInFlight;
    btnRow.appendChild(connectBtn);
    box.appendChild(btnRow);
    var errText = getCachedErrText(effectiveLang);
    var fbText = localPairInFlight ? s.oneClickConnecting : errText;
    var fbCls = localPairInFlight ? "small orca-mt-4" : (errText ? "small orca-mt-4 orca-feedback-err" : "small orca-mt-4");
    box.appendChild(makeEl("div", fbCls, fbText, "wiz-orca-feedback"));
    connectBtn.addEventListener("click", function() {
      connectLocalOrca("replace", {
        lang: effectiveLang,
        onBusyChange: options.onBusyChange,
        onSuccess: function(data, msg) {
          if (options.onConnected) options.onConnected(data.status, msg);
        },
        onError: function(msg, code) {
          if (options.onError) options.onError(msg, code);
        }
      });
    });
    var details = makeEl("details", "wiz-details orca-mt-6", undefined, "wiz-orca-manual-details");
    details.appendChild(makeEl("summary", "orca-manual-summary", s.wizManualFallback));
    details.appendChild(makeEl("div", "small orca-hint orca-mt-6", s.pairHint));
    var openBtn = makeEl("button", "btn btn-sm orca-mt-6", s.wizOpenManualLink, "btn-wiz-orca-open-manual");
    openBtn.type = "button";
    openBtn.addEventListener("click", function() { if (options.onOpenManual) options.onOpenManual(); });
    details.appendChild(openBtn);
    box.appendChild(details);
    return box;
  }

  function buildOrcaWizardMeta(orcaInfo, lang) {
    var s = orcaStrings(lang || document.documentElement.lang || "en");
    var paired = Boolean(orcaInfo && orcaInfo.paired);
    return { badge: paired ? s.wizOrcaPaired : s.wizOrcaPairCode, badgeCls: paired ? "pill pill-ok" : "pill pill-info", hint: s.wizOrcaHint };
  }

  function buildOrcaAiPromptLines(orcaInfo, lang) {
    var zh = (lang || document.documentElement.lang) === "zh";
    var paired = Boolean(orcaInfo && orcaInfo.paired);
    if (zh) {
      return ["   - 接入 Orca（" + (paired ? "已配对" : "未配对") + "）: 仅通过本机官方 Orca CLI 一键连接（127.0.0.1 回环，严禁扫描端口或读取私有凭证文件）或官方 orca://pair 配对码流程接入；未配对时引导我在 Kiteon 控制台点击「一键连接本机 Orca」，远程场景展开手动粘贴并核对指纹。"];
    }
    return ["   - Orca (" + (paired ? "paired" : "not paired") + "): use only one-click local Orca CLI pairing (127.0.0.1 loopback, never scan ports or read private credential files) or the official orca://pair manual flow. Guide me to click One-Click Connect Local Orca in the Kiteon Console (or expand manual paste for remote hosts)."];
  }

  window.kiteonRenderOrcaPanel = renderOrcaPanel;
  window.kiteonSyncOrcaCardLang = syncOrcaCardLang;
  window.kiteonReadOrcaPatch = readOrcaPatch;
  window.kiteonConnectLocalOrca = connectLocalOrca;
  window.kiteonIsLocalOrcaPairInFlight = function() { return localPairInFlight; };
  window.kiteonOpenOrcaManualPanel = openManualPanel;
  window.kiteonBuildOrcaDiscoveryRow = buildOrcaDiscoveryRow;
  window.kiteonBuildOrcaWizardInlineBox = buildOrcaWizardInlineBox;
  window.kiteonBuildOrcaWizardMeta = buildOrcaWizardMeta;
  window.kiteonBuildOrcaAiPromptLines = buildOrcaAiPromptLines;
})();
`;
