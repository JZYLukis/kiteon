/**
 * Standalone bilingual Orca two-step pairing UI script fragment for the local
 * Kiteon Daemon management console.
 *
 * Security rules:
 * - Pasting an `orca://pair` code ONLY fills the input — it NEVER auto-submits.
 * - Zero inline `style="..."` attributes so strict CSP (`default-src 'self'`) passes cleanly.
 */
export const CONSOLE_ORCA_PAIRING_JS = String.raw`
(function() {
  var pendingOrcaPreview = null;
  var lastRenderedOrcaSig = null;

  function orcaStrings(lang) {
    var zh = (lang || document.documentElement.lang) === "zh";
    return zh ? {
      cardTitle: "Orca 桌面桥接",
      cardTag: "桌面实时续接",
      cardDesc: "通过已配对的 E2EE v2 WebSocket 接入 Orca 结构化会话（零私有文件、零端口扫描）。",
      urlLabel: "Orca WebSocket 端点（原地更新，无需重配对）",
      urlPlaceholder: "ws://127.0.0.1:6768",
      updateUrlBtn: "更新端点",
      endpointUpdatedOk: "已原地更新 Orca 端点。",
      title: "Orca 桌面桥接（E2EE v2 两步配对）",
      desc: "仅通过官方 Orca E2EE v2 配对 WebSocket 接入结构化会话（零私有文件读取、零端口扫描）。粘贴配对码不会自动连接。",
      pairHint: "在 Orca 桌面端 Settings > Mobile (local-only) 复制 orca://pair 配对码。",
      inputPlaceholder: "粘贴 orca://pair?code=... 或裸配对码",
      previewBtn: "预检配对码",
      emptyPairInput: "请先粘贴配对码。",
      confirmBtn: "确认信任并连接",
      cancelBtn: "取消",
      unpairBtn: "解除配对",
      insecureLabel: "允许非回环 ws:// 地址（Orca 仍启用 E2EE v2 与公钥钉扎）",
      pairedBadge: "已配对",
      unpairedBadge: "未配对",
      fingerprintLabel: "宿主机公钥指纹：",
      endpointLabel: "目标端点：",
      installIdLabel: "安装 ID：",
      scopeLabel: "作用域：",
      relayLabel: "中继：",
      relayYes: "已包含",
      relayNo: "无",
      changedWarn: "警告：宿主机公钥指纹与当前已配对设备不同！确认将替换现有信任绑定。",
      previewReady: "请核对端点与指纹后点击确认。",
      pairedOk: "已成功配对并热重载 Orca 桥接。",
      unpairedOk: "已解除 Orca 配对。",
      pasteNotice: "已粘贴配对码。请点击「预检配对码」查看指纹，不会自动连接。",
      discTitle: "Orca 桌面桥接（配对码接入）",
      discDesc: "Orca 采用配对码接入（零端口扫描、零私有文件读取）。",
      discGuideUnpaired: "未配对：请点击下方「Orca 桌面桥接」卡片，从桌面端 Settings > Mobile (local-only) 复制 orca://pair 配对码并粘贴。",
      discGuidePaired: "已配对，可直接启用或在下方 Orca 卡片管理端点。",
      discOpenBtn: "前往配对",
      discUseBtn: "启用 Orca",
      wizOrcaPaired: "已配对 · 可直连",
      wizOrcaPairCode: "需配对码接入",
      wizOrcaHint: "通过桌面端 Settings > Mobile 的 orca://pair 配对码接入（零端口扫描），选中后将引导至控制台粘贴配对码。"
    } : {
      cardTitle: "Orca Desktop Bridge",
      cardTag: "Live Desktop Continuity",
      cardDesc: "Bridges structured Orca sessions over paired E2EE v2 WebSocket (zero private files, zero port scans).",
      urlLabel: "Orca WebSocket Endpoint (in-place update, no re-pair)",
      urlPlaceholder: "ws://127.0.0.1:6768",
      updateUrlBtn: "Update Endpoint",
      endpointUpdatedOk: "Orca endpoint updated in place.",
      title: "Orca Desktop Bridge (E2EE v2 Two-Step Pairing)",
      desc: "Connects to structured Orca sessions over paired E2EE v2 WebSocket (zero private files, zero port scans). Pasting never auto-connects.",
      pairHint: "Copy the orca://pair code from Settings > Mobile (local-only) in the Orca desktop app.",
      inputPlaceholder: "Paste orca://pair?code=... or raw pairing code",
      previewBtn: "Preview Pairing Code",
      emptyPairInput: "Please paste a pairing code first.",
      confirmBtn: "Confirm Trust & Connect",
      cancelBtn: "Cancel",
      unpairBtn: "Unpair Orca",
      insecureLabel: "Allow non-loopback plaintext endpoint/relay (Orca still enforces E2EE v2 + pinned key)",
      pairedBadge: "Paired",
      unpairedBadge: "Unpaired",
      fingerprintLabel: "Host key fingerprint: ",
      endpointLabel: "Endpoint: ",
      installIdLabel: "Installation ID: ",
      scopeLabel: "Scope: ",
      relayLabel: "Relay: ",
      relayYes: "Included",
      relayNo: "None",
      changedWarn: "Warning: host key fingerprint differs from the currently paired Orca host!",
      previewReady: "Verify the endpoint and fingerprint, then click Confirm.",
      pairedOk: "Orca paired and hot-reloaded successfully.",
      unpairedOk: "Orca unpaired.",
      pasteNotice: "Pairing code pasted. Click Preview Pairing Code to inspect the fingerprint.",
      discTitle: "Orca Desktop Bridge (Pairing Code)",
      discDesc: "Orca connects via pairing code (zero port scans, zero private file reads).",
      discGuideUnpaired: "Not paired yet: select the Orca Desktop Bridge card below and paste an orca://pair code from Settings > Mobile (local-only).",
      discGuidePaired: "Paired and ready. Enable it below or manage its endpoint in the Orca card.",
      discOpenBtn: "Open Pairing",
      discUseBtn: "Use Orca",
      wizOrcaPaired: "Paired · Ready",
      wizOrcaPairCode: "Pairing code",
      wizOrcaHint: "Uses official Settings > Mobile orca://pair code (zero port scans). Selecting this opens the Orca pairing panel."
    };
  }

  function translateOrcaError(msg, lang) {
    var text = String(msg || "");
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

  function setOrcaFeedback(el, msg, kind) {
    if (!el) return;
    el.textContent = msg || "";
    el.className = kind === "ok"
      ? "small orca-mt-4 orca-feedback-ok"
      : kind === "error"
        ? "small orca-mt-4 orca-feedback-err"
        : "small orca-mt-4";
  }

  function parseJsonSafe(r) {
    return r.text().then(function(text) {
      if (!text) return { ok: false, error: "Empty response (HTTP " + r.status + ")" };
      try { return JSON.parse(text); } catch (e) {
        return { ok: false, error: "Unexpected response (HTTP " + r.status + "): " + text.slice(0, 120) };
      }
    });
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
    var nextSig = JSON.stringify([effectiveLang, Boolean(p.paired), p.hostKeyFingerprint || "", currentUrl, allowInsecureCfg, Boolean(pendingOrcaPreview)]);
    if (!force && host.firstChild && lastRenderedOrcaSig === nextSig) {
      return;
    }
    var active = document.activeElement;
    var existingPairInput = document.getElementById("orca-pair-input");
    var existingUrlInput = document.getElementById("orca-url-input");
    var hasDirtyInput =
      Boolean(pendingOrcaPreview) ||
      Boolean(active && host.contains(active) && (active.tagName === "INPUT" || active.tagName === "TEXTAREA")) ||
      Boolean(existingPairInput && existingPairInput.value.trim().length > 0) ||
      Boolean(existingUrlInput && existingUrlInput.value.trim() !== currentUrl);
    if (!force && host.firstChild && hasDirtyInput) {
      return;
    }
    lastRenderedOrcaSig = nextSig;
    var badgeText = p.paired ? s.pairedBadge : s.unpairedBadge;
    var badgeCls = p.paired ? "pill pill-ok" : "pill";
    var endpointHtml = p.paired
      ? '<div class="field orca-mt-6">' +
        '<label for="orca-url-input">' + s.urlLabel + '</label>' +
        '<div class="orca-row">' +
        '<input class="input mono" id="orca-url-input" type="text" autocomplete="off" value="' + escapeHtml(currentUrl) + '" placeholder="' + s.urlPlaceholder + '" />' +
        '<button class="btn btn-sm" id="btn-orca-update-endpoint" type="button">' + s.updateUrlBtn + '</button>' +
        '</div>' +
        '<label class="checkbox-row orca-mt-4"><input type="checkbox" id="orca-allow-insecure-check"' + (allowInsecureCfg ? ' checked' : '') + ' /> <span>' + s.insecureLabel + '</span></label>' +
        '</div>'
      : "";
    var summaryHtml = p.paired
      ? '<div class="small mono orca-mt-4">' + s.endpointLabel + escapeHtml(currentUrl) +
        ' &middot; ' + s.fingerprintLabel + '<strong>' + escapeHtml(p.hostKeyFingerprint || "") + '</strong>' +
        ' &middot; ' + escapeHtml(p.authKind || "") + '</div>'
      : "";
    var previewHtml = "";
    if (pendingOrcaPreview) {
      var warn = pendingOrcaPreview.existingHostKeyChanged
        ? '<div class="small orca-warn">' + s.changedWarn + '</div>'
        : "";
      var insecureBox = pendingOrcaPreview.requiresInsecureRemoteConfirm
        ? '<label class="checkbox-row orca-mt-6"><input type="checkbox" id="orca-insecure-confirm" /> <span>' + s.insecureLabel + '</span></label>'
        : "";
      var metaParts = [];
      if (pendingOrcaPreview.installationIdPrefix) {
        metaParts.push(s.installIdLabel + escapeHtml(pendingOrcaPreview.installationIdPrefix));
      }
      if (pendingOrcaPreview.scope) {
        metaParts.push(s.scopeLabel + escapeHtml(pendingOrcaPreview.scope));
      }
      metaParts.push(s.relayLabel + (pendingOrcaPreview.hasRelay ? s.relayYes : s.relayNo));
      previewHtml =
        '<div class="orca-preview-box">' +
        '<div class="small mono">' + s.endpointLabel + escapeHtml(pendingOrcaPreview.endpoint) + ' (' + escapeHtml(pendingOrcaPreview.endpointKind) + ')</div>' +
        '<div class="small mono orca-mt-4">' + s.fingerprintLabel + '<strong class="orca-fingerprint">' + escapeHtml(pendingOrcaPreview.hostKeyFingerprint) + '</strong></div>' +
        '<div class="small mono orca-mt-4">' + metaParts.join(' &middot; ') + '</div>' +
        warn + insecureBox +
        '<div class="orca-row">' +
        '<button class="btn btn-primary btn-sm" id="btn-orca-confirm" type="button">' + s.confirmBtn + '</button>' +
        '<button class="btn btn-sm" id="btn-orca-cancel" type="button">' + s.cancelBtn + '</button>' +
        '</div></div>';
    }
    host.innerHTML =
      '<div class="field orca-panel-wrap">' +
      '<div class="orca-panel-header">' +
      '<strong>' + s.title + '</strong><span class="' + badgeCls + '">' + badgeText + '</span></div>' +
      '<div class="small orca-mt-4">' + s.desc + '</div>' +
      '<div class="small orca-hint">' + s.pairHint + '</div>' +
      summaryHtml +
      endpointHtml +
      '<div class="orca-row">' +
      '<input class="input mono" id="orca-pair-input" type="password" autocomplete="off" placeholder="' + s.inputPlaceholder + '" />' +
      '<button class="btn btn-sm" id="btn-orca-preview" type="button">' + s.previewBtn + '</button>' +
      (p.paired ? '<button class="btn btn-sm" id="btn-orca-unpair" type="button">' + s.unpairBtn + '</button>' : '') +
      '</div>' +
      '<div class="small orca-mt-4" id="orca-pair-feedback"></div>' +
      previewHtml +
      '</div>';

    var inputEl = document.getElementById("orca-pair-input");
    var feedbackEl = document.getElementById("orca-pair-feedback");
    if (inputEl && feedbackEl) {
      inputEl.addEventListener("paste", function() {
        setOrcaFeedback(feedbackEl, s.pasteNotice, "info");
      });
    }
    var prevBtn = document.getElementById("btn-orca-preview");
    if (prevBtn) {
      prevBtn.addEventListener("click", function() {
        var val = inputEl ? inputEl.value.trim() : "";
        if (!val) {
          setOrcaFeedback(feedbackEl, s.emptyPairInput, "error");
          return;
        }
        fetch("/api/orca/pair/preview", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ pairingInput: val })
        })
          .then(parseJsonSafe)
          .then(function(data) {
            if (!data.ok) {
              setOrcaFeedback(feedbackEl, translateOrcaError(data.error || "Preview failed", effectiveLang), "error");
              return;
            }
            pendingOrcaPreview = data.preview;
            renderOrcaPanel(status, effectiveLang, { force: true });
            setOrcaFeedback(document.getElementById("orca-pair-feedback"), s.previewReady, "info");
          })
          .catch(function(err) {
            setOrcaFeedback(feedbackEl, String(err), "error");
          });
      });
    }
    var confirmBtn = document.getElementById("btn-orca-confirm");
    if (confirmBtn && pendingOrcaPreview) {
      confirmBtn.addEventListener("click", function() {
        var cancelBtnEl = document.getElementById("btn-orca-cancel");
        var insecureCheck = document.getElementById("orca-insecure-confirm");
        var allowInsecure = Boolean(insecureCheck && insecureCheck.checked);
        confirmBtn.disabled = true;
        if (cancelBtnEl) cancelBtnEl.disabled = true;
        fetch("/api/orca/pair/confirm", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            previewToken: pendingOrcaPreview.previewToken,
            expectedFingerprint: pendingOrcaPreview.hostKeyFingerprint,
            allowInsecureRemote: allowInsecure
          })
        })
          .then(parseJsonSafe)
          .then(function(data) {
            if (!data.ok) {
              var msg = translateOrcaError(data.error || "Confirm failed", effectiveLang);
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
            lastRenderedOrcaSig = null;
            if (data.status && window.kiteonSyncExternalStatus) {
              window.kiteonSyncExternalStatus(data.status);
            }
            renderOrcaPanel(data.status || status, effectiveLang, { force: true });
            setOrcaFeedback(document.getElementById("orca-pair-feedback"), s.pairedOk, "ok");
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
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ orca: patch })
        })
          .then(parseJsonSafe)
          .then(function(data) {
            updateUrlBtn.disabled = false;
            if (!data.ok) {
              if (urlInput) urlInput.value = currentUrl;
              if (insecureInput) insecureInput.checked = allowInsecureCfg;
              setOrcaFeedback(
                document.getElementById("orca-pair-feedback"),
                translateOrcaError(data.error || "Update failed", effectiveLang),
                "error"
              );
              return;
            }
            lastRenderedOrcaSig = null;
            if (data.status && window.kiteonSyncExternalStatus) {
              window.kiteonSyncExternalStatus(data.status, { preserveDraft: true });
            } else {
              renderOrcaPanel(data.status || status, effectiveLang, { force: true });
            }
            setOrcaFeedback(document.getElementById("orca-pair-feedback"), s.endpointUpdatedOk, "ok");
          })
          .catch(function(err) {
            updateUrlBtn.disabled = false;
            if (urlInput) urlInput.value = currentUrl;
            if (insecureInput) insecureInput.checked = allowInsecureCfg;
            setOrcaFeedback(document.getElementById("orca-pair-feedback"), String(err), "error");
          });
      });
    }
    var unpairBtn = document.getElementById("btn-orca-unpair");
    if (unpairBtn) {
      unpairBtn.addEventListener("click", function() {
        fetch("/api/orca/unpair", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({})
        })
          .then(parseJsonSafe)
          .then(function(data) {
            if (!data.ok) {
              setOrcaFeedback(
                document.getElementById("orca-pair-feedback"),
                translateOrcaError(data.error || "Unpair failed", effectiveLang),
                "error"
              );
              return;
            }
            pendingOrcaPreview = null;
            lastRenderedOrcaSig = null;
            if (data.status && window.kiteonSyncExternalStatus) {
              window.kiteonSyncExternalStatus(data.status);
            }
            renderOrcaPanel(data.status || { orcaPairing: { paired: false } }, effectiveLang, { force: true });
            setOrcaFeedback(document.getElementById("orca-pair-feedback"), s.unpairedOk, "ok");
          })
          .catch(function(err) {
            setOrcaFeedback(document.getElementById("orca-pair-feedback"), String(err), "error");
          });
      });
    }
  }

  function escapeHtml(str) {
    return String(str)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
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
    return {
      url: raw ? raw : null,
      allowInsecureRemote: Boolean(insecureEl && insecureEl.checked)
    };
  }

  function readOrcaPatch() {
    var orcaCard = document.getElementById("choice-orca");
    if (orcaCard && !orcaCard.classList.contains("selected") && orcaCard.getAttribute("aria-pressed") !== "true") {
      return undefined;
    }
    return readOrcaPatchRaw();
  }

  function buildOrcaDiscoveryRow(orcaInfo, lang, onAction) {
    var s = orcaStrings(lang || document.documentElement.lang || "en");
    var paired = Boolean(orcaInfo && orcaInfo.paired);
    var row = document.createElement("div");
    row.className = "list-item row-between";
    var left = document.createElement("div");
    var head = document.createElement("div");
    head.className = "row";
    var title = document.createElement("strong");
    title.textContent = s.discTitle;
    var badge = document.createElement("span");
    badge.className = paired ? "pill pill-ok" : "pill pill-info";
    badge.textContent = paired ? s.pairedBadge : s.unpairedBadge;
    head.appendChild(title);
    head.appendChild(badge);
    var desc = document.createElement("div");
    desc.className = "small";
    desc.textContent = s.discDesc + " " + (paired ? s.discGuidePaired : s.discGuideUnpaired);
    left.appendChild(head);
    left.appendChild(desc);
    var btn = document.createElement("button");
    btn.className = paired ? "btn btn-sm btn-primary" : "btn btn-sm";
    btn.type = "button";
    btn.textContent = paired ? s.discUseBtn : s.discOpenBtn;
    btn.addEventListener("click", function() {
      if (typeof onAction === "function") onAction(paired);
    });
    row.appendChild(left);
    row.appendChild(btn);
    return row;
  }

  function buildOrcaWizardMeta(orcaInfo, lang) {
    var s = orcaStrings(lang || document.documentElement.lang || "en");
    var paired = Boolean(orcaInfo && orcaInfo.paired);
    return {
      badge: paired ? s.wizOrcaPaired : s.wizOrcaPairCode,
      badgeCls: paired ? "pill pill-ok" : "pill pill-info",
      hint: s.wizOrcaHint
    };
  }

  function buildOrcaAiPromptLines(orcaInfo, lang) {
    var zh = (lang || document.documentElement.lang) === "zh";
    var paired = Boolean(orcaInfo && orcaInfo.paired);
    if (zh) {
      return [
        "   - 接入 Orca（" + (paired ? "已配对" : "未配对") + "）: 仅通过官方 orca://pair 配对码流程接入（严禁扫描端口或读取私有凭证文件）；引导我在 Orca 桌面端 Settings > Mobile (local-only) 复制 orca://pair 配对码，然后打开 Kiteon 本地控制台 #backend 的「Orca 桌面桥接」卡片完成两步预览指纹与确认配对。"
      ];
    }
    return [
      "   - Orca (" + (paired ? "paired" : "not paired") + "): use only the official orca://pair pairing flow (never scan ports or read private credential files). Guide me to copy an orca://pair code from Orca Settings > Mobile (local-only), then open Kiteon Local Console #backend -> Orca Desktop Bridge to preview the fingerprint and confirm pairing."
    ];
  }

  window.kiteonRenderOrcaPanel = renderOrcaPanel;
  window.kiteonSyncOrcaCardLang = syncOrcaCardLang;
  window.kiteonReadOrcaPatch = readOrcaPatch;
  window.kiteonBuildOrcaDiscoveryRow = buildOrcaDiscoveryRow;
  window.kiteonBuildOrcaWizardMeta = buildOrcaWizardMeta;
  window.kiteonBuildOrcaAiPromptLines = buildOrcaAiPromptLines;
})();
`;
