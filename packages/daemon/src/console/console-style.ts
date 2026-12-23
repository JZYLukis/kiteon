export const BRAND_MARK_SVG = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" fill="none">
  <g transform="translate(32.5 27.0) rotate(22)">
    <path d="M-1.35 -20.2L-19.2 -1.35H-11.6C-5.7 -1.8 -1.8 -5.7 -1.35 -11.6V-20.2Z" fill="#0F766E"/>
    <path d="M1.35 -20.2L19.2 -1.35H11.6C5.7 -1.8 1.8 -5.7 1.35 -11.6V-20.2Z" fill="#50A9A1"/>
    <path d="M-1.35 31.2L-19.4 1.35H-11.6C-5.7 1.8 -1.8 5.7 -1.35 11.6V31.2Z" fill="#50A9A1"/>
    <path d="M1.35 31.2L19.4 1.35H11.6C5.7 1.8 1.8 5.7 1.35 11.6V31.2Z" fill="#0F766E"/>
  </g>
</svg>
`;

export const CONSOLE_CSS = `:root {
  --bg: #f8fafc;
  --surface: #ffffff;
  --surface-subtle: #f1f5f9;
  --border: #e2e8f0;
  --border-strong: #cbd5e1;
  --text: #0f172a;
  --text-secondary: #475569;
  --text-muted: #64748b;
  --accent: #0f766e;
  --accent-hover: #0d5e58;
  --accent-soft: #f0fdfa;
  --accent-border: #99f6e4;
  --ok-bg: #ecfdf5;
  --ok-text: #065f46;
  --info-bg: #eff6ff;
  --info-text: #1d4ed8;
  --warn-bg: #fffbeb;
  --warn-text: #92400e;
  --danger-bg: #fef2f2;
  --danger-text: #991b1b;
  --danger-btn: #b91c1c;
  --radius: 12px;
  --radius-sm: 8px;
  --shadow: 0 1px 2px rgba(15, 23, 42, 0.05);
  --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
  --sans: system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
}

* {
  box-sizing: border-box;
}

body {
  margin: 0;
  font-family: var(--sans);
  background: var(--bg);
  color: var(--text);
  line-height: 1.5;
  -webkit-font-smoothing: antialiased;
}

.app-shell {
  max-width: 1080px;
  margin: 0 auto;
  padding: 20px 20px 56px;
}

.topbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 14px 18px;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  box-shadow: var(--shadow);
  margin-bottom: 16px;
}

.brand {
  display: flex;
  align-items: center;
  gap: 12px;
}

.brand img {
  width: 34px;
  height: 34px;
}

.brand-title {
  font-size: 17px;
  font-weight: 700;
  letter-spacing: -0.01em;
}

.brand-sub {
  font-size: 12px;
  color: var(--text-muted);
}

.topbar-right {
  display: flex;
  align-items: center;
  gap: 10px;
  flex-wrap: wrap;
}

.tabs {
  display: flex;
  gap: 6px;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 6px;
  margin-bottom: 18px;
  overflow-x: auto;
}

.tab-btn {
  border: none;
  background: transparent;
  color: var(--text-secondary);
  font-family: inherit;
  font-size: 14px;
  font-weight: 600;
  padding: 9px 14px;
  border-radius: var(--radius-sm);
  cursor: pointer;
  white-space: nowrap;
  transition: background 0.15s ease, color 0.15s ease;
}

.tab-btn:hover {
  background: var(--surface-subtle);
  color: var(--text);
}

.tab-btn.active {
  background: var(--accent);
  color: #ffffff;
}

.panel {
  display: none;
}

.panel.active {
  display: block;
}

.grid-2 {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 16px;
}

.grid-4 {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  gap: 12px;
  margin-bottom: 16px;
}

@media (max-width: 820px) {
  .grid-2 {
    grid-template-columns: 1fr;
  }
  .grid-4 {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }
}

.card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 18px;
  box-shadow: var(--shadow);
  margin-bottom: 16px;
}

.card h2 {
  margin: 0 0 6px;
  font-size: 16px;
  font-weight: 700;
}

.card h3 {
  margin: 14px 0 8px;
  font-size: 14px;
  font-weight: 700;
}

.muted {
  color: var(--text-secondary);
  font-size: 13px;
}

.small {
  font-size: 12px;
  color: var(--text-muted);
}

.kpi-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 14px 16px;
  box-shadow: var(--shadow);
}

.kpi-label {
  font-size: 12px;
  color: var(--text-muted);
  margin-bottom: 4px;
}

.kpi-value {
  font-size: 15px;
  font-weight: 700;
  word-break: break-word;
}

.pill {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 12px;
  font-weight: 600;
  padding: 3px 9px;
  border-radius: 999px;
  border: 1px solid transparent;
  white-space: nowrap;
}

.pill-ok {
  background: var(--ok-bg);
  color: var(--ok-text);
  border-color: #a7f3d0;
}

.pill-info {
  background: var(--info-bg);
  color: var(--info-text);
  border-color: #bfdbfe;
}

.pill-warn {
  background: var(--warn-bg);
  color: var(--warn-text);
  border-color: #fde68a;
}

.pill-danger {
  background: var(--danger-bg);
  color: var(--danger-text);
  border-color: #fecaca;
}

.pill-neutral {
  background: var(--surface-subtle);
  color: var(--text-secondary);
  border-color: var(--border);
}

.dot {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  display: inline-block;
  background: var(--text-muted);
}

.dot-ok { background: #10b981; }
.dot-warn { background: #f59e0b; }
.dot-danger { background: #ef4444; }
.dot-neutral { background: #94a3b8; }

.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  font-family: inherit;
  font-size: 13px;
  font-weight: 600;
  padding: 8px 14px;
  border-radius: var(--radius-sm);
  border: 1px solid var(--border-strong);
  background: var(--surface);
  color: var(--text);
  cursor: pointer;
  transition: background 0.15s ease, border-color 0.15s ease;
}

.btn:hover:not(:disabled) {
  background: var(--surface-subtle);
}

.btn:disabled {
  opacity: 0.55;
  cursor: not-allowed;
}

.btn-primary {
  background: var(--accent);
  border-color: var(--accent);
  color: #ffffff;
}

.btn-primary:hover:not(:disabled) {
  background: var(--accent-hover);
  border-color: var(--accent-hover);
}

.btn-danger {
  background: var(--danger-bg);
  border-color: #fecaca;
  color: var(--danger-text);
}

.btn-danger:hover:not(:disabled) {
  background: #fee2e2;
}

.btn-sm {
  padding: 5px 10px;
  font-size: 12px;
}

.row {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}

.row-between {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  flex-wrap: wrap;
}

.field {
  margin-bottom: 12px;
}

.field label {
  display: block;
  font-size: 13px;
  font-weight: 600;
  margin-bottom: 4px;
  color: var(--text);
}

.input,
.select {
  width: 100%;
  font-family: inherit;
  font-size: 13px;
  padding: 8px 10px;
  border: 1px solid var(--border-strong);
  border-radius: var(--radius-sm);
  background: var(--surface);
  color: var(--text);
}

.input:focus,
.select:focus {
  outline: 2px solid var(--accent-border);
  border-color: var(--accent);
}

.mono {
  font-family: var(--mono);
  font-size: 12px;
}

.code-box {
  font-family: var(--mono);
  font-size: 12px;
  background: var(--surface-subtle);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  padding: 10px 12px;
  overflow-x: auto;
  white-space: pre-wrap;
  word-break: break-all;
  margin: 8px 0;
}

.qr-wrap {
  display: flex;
  gap: 18px;
  align-items: flex-start;
  flex-wrap: wrap;
  margin-top: 12px;
}

.qr-frame {
  width: 220px;
  height: 220px;
  padding: 10px;
  background: #ffffff;
  border: 1px solid var(--border);
  border-radius: var(--radius);
  display: flex;
  align-items: center;
  justify-content: center;
  flex-shrink: 0;
}

.qr-frame img {
  width: 100%;
  height: 100%;
  object-fit: contain;
}

.qr-meta {
  flex: 1;
  min-width: 240px;
}

.notice {
  background: var(--accent-soft);
  border: 1px solid var(--accent-border);
  color: #115e59;
  border-radius: var(--radius-sm);
  padding: 10px 12px;
  font-size: 13px;
  margin: 10px 0;
}

.warn-box {
  background: var(--warn-bg);
  border: 1px solid #fde68a;
  color: var(--warn-text);
  border-radius: var(--radius-sm);
  padding: 10px 12px;
  font-size: 13px;
  margin: 10px 0;
}

.list-item {
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  padding: 10px 12px;
  margin-bottom: 8px;
  background: var(--surface);
}

.backend-choice {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
  gap: 12px;
  margin: 10px 0 14px;
}

@media (min-width: 960px) {
  .backend-choice {
    grid-template-columns: repeat(3, minmax(0, 1fr));
  }
}

@media (max-width: 640px) {
  .backend-choice {
    grid-template-columns: 1fr;
  }
}

.choice-card {
  border: 2px solid var(--border);
  border-radius: var(--radius);
  padding: 12px 14px;
  cursor: pointer;
  background: var(--surface);
  text-align: left;
  font-family: inherit;
}

.choice-card.selected {
  border-color: var(--accent);
  background: var(--accent-soft);
}

.cap-table {
  width: 100%;
  border-collapse: collapse;
  font-size: 13px;
  margin-top: 8px;
}

.cap-table th,
.cap-table td {
  text-align: left;
  padding: 8px 10px;
  border-bottom: 1px solid var(--border);
  vertical-align: top;
}

.cap-table th {
  font-size: 12px;
  color: var(--text-muted);
  font-weight: 600;
  background: var(--surface-subtle);
}

.step-card {
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 16px;
  margin-bottom: 14px;
  background: var(--surface);
}

.step-badge {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 24px;
  height: 24px;
  border-radius: 50%;
  background: var(--accent);
  color: #ffffff;
  font-size: 12px;
  font-weight: 700;
  margin-right: 8px;
}

.log-list {
  font-family: var(--mono);
  font-size: 12px;
  max-height: 420px;
  overflow-y: auto;
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
  background: #0f172a;
  color: #e2e8f0;
  padding: 10px;
}

.log-line {
  padding: 3px 4px;
  border-bottom: 1px solid rgba(148, 163, 184, 0.14);
  word-break: break-word;
}

.log-warn { color: #fcd34d; }
.log-error { color: #fca5a5; }
.log-meta { color: #94a3b8; margin-right: 6px; }

.orca-panel-wrap { margin-top: 12px; }
.orca-panel-header { display: flex; justify-content: space-between; align-items: center; }
.orca-local-box { border: 1px solid var(--accent-border); background: var(--accent-soft); border-radius: var(--radius-sm); padding: 12px; margin-top: 10px; }
.orca-manual-summary { cursor: pointer; font-size: 13px; font-weight: 500; color: var(--text-secondary); }
.orca-disc-actions { display: flex; align-items: center; gap: 6px; flex-shrink: 0; }
.orca-preview-box { border: 1px solid var(--border); border-radius: 8px; padding: 10px; margin-top: 8px; }
.orca-warn { color: var(--danger-text); font-weight: 600; margin-top: 6px; }
.orca-fingerprint { letter-spacing: 0.06em; }
.orca-row { display: flex; gap: 8px; margin-top: 8px; align-items: center; }
.orca-row .input { flex: 1; min-width: 0; }
.orca-row .btn { flex-shrink: 0; white-space: nowrap; }
.orca-hint { margin-top: 4px; color: var(--text-muted, #64748b); }
.orca-feedback-ok { color: var(--ok-text, #15803d); font-weight: 500; }
.orca-feedback-err { color: var(--danger-text); font-weight: 500; }
.orca-mt-4 { margin-top: 4px; }
.orca-mt-6 { margin-top: 6px; }

.toast {
  position: fixed;
  right: 20px;
  bottom: 20px;
  max-width: 420px;
  background: #0f172a;
  color: #ffffff;
  padding: 10px 14px;
  border-radius: var(--radius-sm);
  font-size: 13px;
  box-shadow: 0 8px 24px rgba(15, 23, 42, 0.22);
  opacity: 0;
  pointer-events: none;
  transform: translateY(8px);
  transition: opacity 0.2s ease, transform 0.2s ease;
  z-index: 999;
}

.toast.show {
  opacity: 1;
  transform: translateY(0);
}

.toast.error {
  background: var(--danger-btn);
}

.locked-shell {
  max-width: 460px;
  margin: 72px auto;
  padding: 0 18px;
}

.hidden {
  display: none !important;
}

.checkbox-row {
  display: flex;
  align-items: center;
  gap: 8px;
  margin: 8px 0;
  font-size: 13px;
}

.wizard-shell {
  display: block;
}

body.onboarding-mode .app-shell {
  max-width: 640px;
  padding-top: 28px;
}

body.onboarding-mode .topbar {
  border-bottom: none;
  padding-bottom: 6px;
  margin-bottom: 12px;
}

body.onboarding-mode #hdr-subtitle,
body.onboarding-mode #hdr-continuity,
body.onboarding-mode #hdr-relay-pill,
body.onboarding-mode #btn-view-mode {
  display: none !important;
}

.wiz-progress {
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  margin-bottom: 16px;
}

.wiz-progress-dot {
  width: 28px;
  height: 4px;
  border-radius: 999px;
  background: var(--border);
  transition: background 0.2s ease, width 0.2s ease;
}

.wiz-progress-dot.active {
  width: 42px;
  background: var(--accent);
}

.wiz-progress-dot.done {
  background: var(--accent-border);
}

.wiz-step-panel {
  display: none;
}

.wiz-step-panel.active {
  display: block;
}

.wiz-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 16px;
  padding: 26px 24px;
  box-shadow: 0 2px 10px rgba(15, 23, 42, 0.04);
}

.wiz-hero-title {
  font-size: 21px;
  font-weight: 700;
  letter-spacing: -0.02em;
  margin: 0 0 6px;
}

.wiz-hero-desc {
  font-size: 14px;
  color: var(--text-secondary);
  margin: 0 0 20px;
}

.wiz-choice-stack {
  display: flex;
  flex-direction: column;
  gap: 12px;
}

.wiz-hero-card {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 14px;
  width: 100%;
  padding: 18px 18px;
  background: var(--surface);
  border: 2px solid var(--border);
  border-radius: 12px;
  text-align: left;
  cursor: pointer;
  font-family: inherit;
  color: var(--text);
  transition: border-color 0.15s ease, background 0.15s ease, transform 0.12s ease;
}

.wiz-hero-card:hover {
  border-color: var(--accent);
  background: var(--accent-soft);
}

.wiz-hero-card.selected {
  border-color: var(--accent);
  background: var(--accent-soft);
}

.wiz-hero-card-title {
  font-size: 15px;
  font-weight: 700;
  margin-bottom: 4px;
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}

.wiz-hero-card-desc {
  font-size: 13px;
  color: var(--text-secondary);
  line-height: 1.5;
}

.wiz-hero-arrow {
  color: var(--text-muted);
  font-size: 18px;
  line-height: 1;
  padding-top: 2px;
  flex-shrink: 0;
}

.wiz-q-block {
  margin-top: 18px;
}

.wiz-q-label {
  font-size: 14px;
  font-weight: 600;
  margin-bottom: 10px;
  color: var(--text);
}

.wiz-pill-group {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
}

.wiz-opt-pill {
  padding: 8px 14px;
  border-radius: 999px;
  border: 1.5px solid var(--border-strong);
  background: var(--surface);
  color: var(--text);
  font-family: inherit;
  font-size: 13px;
  font-weight: 500;
  cursor: pointer;
  transition: border-color 0.15s ease, background 0.15s ease, color 0.15s ease;
}

.wiz-opt-pill:hover {
  border-color: var(--accent);
}

.wiz-opt-pill.selected {
  border-color: var(--accent);
  background: var(--accent);
  color: #ffffff;
}

.wiz-tool-grid {
  display: grid;
  grid-template-columns: 1fr;
  gap: 10px;
  margin: 14px 0;
}

.wiz-tool-card {
  display: flex;
  flex-direction: column;
  gap: 4px;
  padding: 14px 16px;
  background: var(--surface);
  border: 2px solid var(--border);
  border-radius: var(--radius);
  text-align: left;
  cursor: pointer;
  font-family: inherit;
  color: var(--text);
  transition: border-color 0.15s ease, background 0.15s ease;
}

.wiz-tool-card:hover {
  border-color: var(--border-strong);
}

.wiz-tool-card.selected {
  border-color: var(--accent);
  background: var(--accent-soft);
}

.wiz-prompt-box {
  max-height: 210px;
  overflow-y: auto;
  font-size: 12px;
  line-height: 1.5;
  margin: 10px 0 14px;
}

.wiz-watch-bar {
  display: flex;
  align-items: center;
  gap: 10px;
  padding: 10px 14px;
  border-radius: var(--radius-sm);
  background: var(--surface-subtle);
  border: 1px solid var(--border);
  font-size: 13px;
  color: var(--text-secondary);
  margin-top: 14px;
}

.pulse-dot {
  width: 9px;
  height: 9px;
  border-radius: 50%;
  background: var(--accent);
  flex-shrink: 0;
  animation: kiteon-pulse 1.6s ease-in-out infinite;
}

@keyframes kiteon-pulse {
  0%, 100% { opacity: 1; transform: scale(1); }
  50% { opacity: 0.35; transform: scale(0.85); }
}

.wiz-details {
  margin-top: 14px;
  padding: 10px 14px;
  background: var(--surface-subtle);
  border: 1px solid var(--border);
  border-radius: var(--radius-sm);
}

.wiz-details > summary {
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
  color: var(--text-secondary);
}

.wiz-actions {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  margin-top: 22px;
  flex-wrap: wrap;
}

.wiz-qr-center {
  display: flex;
  flex-direction: column;
  align-items: center;
  text-align: center;
  margin: 18px 0 10px;
}

.wiz-qr-box {
  background: #ffffff;
  border: 1px solid var(--border);
  border-radius: 16px;
  padding: 16px;
  display: flex;
  align-items: center;
  justify-content: center;
  box-shadow: 0 4px 16px rgba(15, 23, 42, 0.06);
}

.wiz-qr-box img {
  width: 240px;
  height: 240px;
  display: block;
}

.wiz-qr-status {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  margin-top: 14px;
  font-size: 13px;
  color: var(--text-secondary);
}

.wiz-success-icon {
  width: 52px;
  height: 52px;
  border-radius: 50%;
  background: var(--accent-soft);
  border: 2px solid var(--accent-border);
  color: var(--accent);
  display: flex;
  align-items: center;
  justify-content: center;
  font-size: 24px;
  font-weight: 700;
  margin-bottom: 14px;
}

.wiz-shortcut-card {
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 14px 16px;
  background: var(--surface-subtle);
  margin-top: 14px;
}

.wiz-shortcut-item {
  display: flex;
  align-items: flex-start;
  gap: 10px;
  padding: 6px 0;
  cursor: pointer;
}

.wiz-shortcut-item input {
  margin-top: 3px;
}

.mt-8 {
  margin-top: 8px;
}

.mt-10 {
  margin-top: 10px;
}

.wiz-footer-bar {
  text-align: center;
  margin-top: 16px;
}

.link-btn {
  background: none;
  border: none;
  padding: 4px 8px;
  font-family: inherit;
  font-size: 12px;
  color: var(--text-muted);
  cursor: pointer;
  text-decoration: underline;
  text-underline-offset: 3px;
}

.link-btn:hover {
  color: var(--text-secondary);
}

@media (max-width: 760px) {
  .wiz-card {
    padding: 20px 16px;
  }
}
`;

export const CONSOLE_APP_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Kiteon Daemon Console</title>
  <link rel="icon" type="image/svg+xml" href="/brand.svg" />
  <link rel="stylesheet" href="/console.css" />
</head>
<body>
  <div class="app-shell">
    <header class="topbar">
      <div class="brand">
        <img src="/brand.svg" alt="Kiteon" />
        <div>
          <div class="brand-title" id="t-app-title">Kiteon Daemon Console</div>
          <div class="brand-sub" id="hdr-subtitle">127.0.0.1 loopback management</div>
        </div>
      </div>
      <div class="topbar-right">
        <span class="pill pill-neutral" id="hdr-continuity">...</span>
        <span class="pill pill-neutral" id="hdr-relay-pill">...</span>
        <button class="btn btn-sm" id="btn-view-mode" type="button">Advanced Settings</button>
        <button class="btn btn-sm" id="btn-lang" type="button">中文</button>
      </div>
    </header>

    <section id="wizard-shell" class="wizard-shell hidden" aria-label="Guided Setup">
      <div class="wiz-progress hidden" id="wiz-progress-bar" aria-hidden="true">
        <span class="wiz-progress-dot" id="wiz-dot-1"></span>
        <span class="wiz-progress-dot" id="wiz-dot-2"></span>
        <span class="wiz-progress-dot" id="wiz-dot-3"></span>
        <span class="wiz-progress-dot" id="wiz-dot-4"></span>
      </div>

      <!-- Screen 0: Landing Split (AI Agent One-Click Setup vs Guided Questionnaire) -->
      <div class="wiz-step-panel active" id="wiz-step-0">
        <div class="wiz-card">
          <h2 class="wiz-hero-title" id="t-wiz-home-title">Connect Your Computer &amp; Phone</h2>
          <p class="wiz-hero-desc" id="t-wiz-home-desc">Choose the easiest way to get started. Takes about 1 minute.</p>
          <div class="wiz-choice-stack">
            <button class="wiz-hero-card" id="btn-wiz-track-ai" type="button">
              <div>
                <div class="wiz-hero-card-title">
                  <span id="t-wiz-ai-card-title">One-Click Setup via Your AI Agent</span>
                  <span class="pill pill-ok" id="t-wiz-rec-badge">Recommended</span>
                </div>
                <div class="wiz-hero-card-desc" id="t-wiz-ai-card-desc">Copy one prompt to the AI coding assistant you already use (Claude Code, Antigravity, Cursor, Codex, OpenCode, etc.) and let it configure everything automatically.</div>
              </div>
              <span class="wiz-hero-arrow">&rarr;</span>
            </button>
            <button class="wiz-hero-card" id="btn-wiz-track-manual" type="button">
              <div>
                <div class="wiz-hero-card-title">
                  <span id="t-wiz-manual-card-title">Guided Step-by-Step Setup</span>
                </div>
                <div class="wiz-hero-card-desc" id="t-wiz-manual-card-desc">Answer 2 quick questions about how you code on desktop, then scan a QR code on your phone.</div>
              </div>
              <span class="wiz-hero-arrow">&rarr;</span>
            </button>
          </div>
        </div>
      </div>

      <!-- Track A: AI Agent One-Click Setup -->
      <div class="wiz-step-panel" id="wiz-step-ai">
        <div class="wiz-card">
          <h2 class="wiz-hero-title" id="t-wiz-ai-title">Let Your AI Agent Configure Kiteon</h2>
          <p class="wiz-hero-desc" id="t-wiz-ai-desc">Copy the prompt below and paste it into any AI coding assistant on this computer.</p>
          <label class="checkbox-row">
            <input type="checkbox" id="wiz-ai-include-relay" />
            <span id="t-wiz-ai-relay-opt">Also help set up 4G/5G remote access away from home (optional)</span>
          </label>
          <div class="code-box wiz-prompt-box" id="wiz-ai-prompt">...</div>
          <div class="row">
            <button class="btn btn-primary" id="btn-wiz-copy-prompt" type="button">Copy Prompt</button>
          </div>
          <div class="wiz-watch-bar" id="wiz-ai-watch-box">
            <span class="pulse-dot" id="wiz-ai-watch-dot"></span>
            <span id="wiz-ai-watch-text">Listening for config updates automatically...</span>
          </div>
          <div class="wiz-actions">
            <button class="btn" id="btn-wiz-ai-back" type="button">&larr; Back</button>
            <div class="row">
              <button class="btn btn-sm hidden" id="btn-wiz-ai-reprobe" type="button">Re-check</button>
              <button class="btn" id="btn-wiz-ai-next" type="button">Already Configured? Go to QR &rarr;</button>
            </div>
          </div>
        </div>
      </div>

      <!-- Track B Step 1: Quick Questionnaire -->
      <div class="wiz-step-panel" id="wiz-step-1">
        <div class="wiz-card">
          <h2 class="wiz-hero-title" id="t-wiz-s1-title">How Do You Usually Code with AI on This Computer?</h2>
          <p class="wiz-hero-desc" id="t-wiz-s1-desc">We will match the cleanest setup for your workflow.</p>
          <div class="wiz-choice-stack" id="wiz-survey-q1"></div>
          <div id="wiz-survey-q2-wrap" class="hidden">
            <div class="wiz-q-block">
              <div class="wiz-q-label" id="t-wiz-q2-model">Which AI models do you mainly use?</div>
              <div class="wiz-pill-group" id="wiz-survey-model"></div>
            </div>
            <div class="wiz-q-block">
              <div class="wiz-q-label" id="t-wiz-q2-billing">How do you usually pay for or access them?</div>
              <div class="wiz-pill-group" id="wiz-survey-billing"></div>
            </div>
          </div>
          <div class="wiz-q-block">
            <div class="wiz-q-label" id="t-wiz-q3-net">Where do you plan to use Kiteon?</div>
            <div class="wiz-pill-group" id="wiz-survey-network"></div>
          </div>
          <div class="wiz-actions">
            <button class="btn" id="btn-wiz-back-1" type="button">&larr; Back</button>
            <button class="btn btn-primary" id="btn-wiz-next-1" type="button">Next &rarr;</button>
          </div>
        </div>
      </div>

      <!-- Track B Step 2: Matched Tool Selection + Automatic Silent Check -->
      <div class="wiz-step-panel" id="wiz-step-2">
        <div class="wiz-card">
          <div class="row-between">
            <div>
              <h2 class="wiz-hero-title" id="t-wiz-s2-title">Choose Your Tool</h2>
              <p class="wiz-hero-desc" id="t-wiz-s2-desc">Matched to your workflow.</p>
            </div>
            <button class="btn btn-sm" id="btn-wiz-rescan" type="button">Rescan</button>
          </div>
          <div id="wiz-detected-tools" class="wiz-tool-grid"></div>
          <div id="wiz-empty-hint" class="warn-box hidden"></div>
          <details class="wiz-details hidden" id="wiz-more-tools">
            <summary id="t-wiz-more-tools">Show other supported tools</summary>
            <div id="wiz-uninstalled-tools" class="wiz-tool-grid"></div>
          </details>
          <div id="wiz-probe-list" class="hidden"></div>
          <div class="wiz-actions">
            <button class="btn" id="btn-wiz-back-2" type="button">&larr; Back</button>
            <div class="row">
              <button class="btn btn-sm hidden" id="btn-wiz-reprobe" type="button">Re-check</button>
              <button class="btn btn-sm hidden" id="btn-wiz-skip-2" type="button">Continue Anyway</button>
              <button class="btn btn-primary" id="btn-wiz-next-2" type="button">Next: Show QR Code &rarr;</button>
            </div>
          </div>
        </div>
      </div>

      <!-- Step 3: Minimalist Centered QR Pairing -->
      <div class="wiz-step-panel" id="wiz-step-3">
        <div class="wiz-card">
          <h2 class="wiz-hero-title" id="t-wiz-s3-title">Scan with Kiteon Mobile</h2>
          <p class="wiz-hero-desc" id="t-wiz-s3-desc">Keep your phone on the same Wi-Fi, open Kiteon Mobile, and tap Scan QR.</p>
          <div class="wiz-qr-center">
            <div class="wiz-qr-box">
              <img id="wiz-qr-img" alt="Kiteon Pairing QR" />
            </div>
            <div class="wiz-qr-status" id="wiz-qr-waiting">
              <span class="pulse-dot" id="wiz-qr-dot"></span>
              <span id="t-wiz-qr-waiting">Waiting for your phone to scan...</span>
              <button class="btn btn-sm hidden" id="btn-wiz-qr-expired-refresh" type="button">Refresh QR</button>
            </div>
          </div>
          <details class="wiz-details" id="wiz-qr-fallback">
            <summary id="t-wiz-qr-fallback-sum">Having trouble scanning? Alternative options</summary>
            <div class="row mt-10">
              <select class="select hidden" id="wiz-qr-iface"></select>
              <button class="btn btn-sm" id="btn-wiz-refresh-qr" type="button">Refresh QR</button>
              <button class="btn btn-sm" id="btn-wiz-copy-uri" type="button">Copy Pairing Link</button>
            </div>
            <div class="row mt-8" id="wiz-qr-pills"></div>
            <div class="code-box" id="wiz-qr-uri">...</div>
          </details>
          <div class="wiz-actions">
            <button class="btn" id="btn-wiz-back-3" type="button">&larr; Back</button>
            <button class="btn btn-sm hidden" id="btn-wiz-already-paired" type="button">Continue &rarr;</button>
          </div>
        </div>
      </div>

      <!-- Step 4: Connected Success & Quick Convenience Finish -->
      <div class="wiz-step-panel" id="wiz-step-4">
        <div class="wiz-card">
          <div class="wiz-success-icon">&#10003;</div>
          <h2 class="wiz-hero-title" id="t-wiz-s4-title">Your Phone Is Connected!</h2>
          <p class="wiz-hero-desc" id="t-wiz-s4-desc">End-to-end encrypted link is live. You can start using Kiteon Mobile right now.</p>

          <div class="wiz-shortcut-card hidden" id="wiz-shortcuts-card">
            <label class="wiz-shortcut-item">
              <input type="checkbox" id="wiz-chk-desktop" />
              <div>
                <strong id="t-wiz-sc-desktop">Create Desktop Shortcut</strong>
                <div class="small" id="t-wiz-sc-desktop-sub">Launch Kiteon directly from your Desktop next time without opening folders.</div>
              </div>
            </label>
            <label class="wiz-shortcut-item">
              <input type="checkbox" id="wiz-chk-autostart" />
              <div>
                <strong id="t-wiz-sc-autostart">Start Quietly at Windows Login</strong>
                <div class="small" id="t-wiz-sc-autostart-sub">Runs silently in the system tray when your computer boots (no popup window).</div>
              </div>
            </label>
          </div>

          <div class="wiz-shortcut-card hidden" id="wiz-remote-card">
            <div class="row-between">
              <div>
                <strong id="t-wiz-remote-title">Need 4G/5G access away from home?</strong>
                <div class="small" id="t-wiz-remote-desc">Set up your own free personal Blind Relay in 3 steps (no VPN required).</div>
              </div>
              <button class="btn btn-sm" id="btn-wiz-open-relay" type="button">Set Up 4G/5G Relay</button>
            </div>
          </div>

          <div class="wiz-actions">
            <span class="small" id="t-wiz-tray-note">You can close this tab anytime — Kiteon stays running in your system tray.</span>
            <button class="btn btn-primary" id="btn-wiz-finish" type="button">Open Full Console</button>
          </div>
        </div>
      </div>

      <div class="wiz-footer-bar">
        <button class="link-btn" id="btn-wiz-to-advanced" type="button">Advanced Console</button>
      </div>
    </section>

    <div id="advanced-shell">
    <nav class="tabs" aria-label="Console Sections">
      <button class="tab-btn active" data-tab="pairing" id="tab-btn-pairing" type="button">Overview &amp; Pairing</button>
      <button class="tab-btn" data-tab="backend" id="tab-btn-backend" type="button">Backend &amp; Engines</button>
      <button class="tab-btn" data-tab="relay" id="tab-btn-relay" type="button">Blind Relay</button>
      <button class="tab-btn" data-tab="diagnostics" id="tab-btn-diagnostics" type="button">Diagnostics &amp; Logs</button>
    </nav>

    <section class="panel active" id="panel-pairing">
      <div class="grid-4" id="kpi-strip"></div>

      <div class="card">
        <div class="row-between">
          <div>
            <h2 id="t-pair-title">Pair Kiteon Mobile</h2>
            <div class="muted" id="t-pair-desc">Scan with Kiteon Mobile. Single-use token is HMAC-bound to the E2EE handshake transcript.</div>
          </div>
          <div class="row">
            <select class="select" id="qr-iface-select"></select>
            <button class="btn btn-primary" id="btn-refresh-qr" type="button">Refresh QR</button>
          </div>
        </div>
        <div class="qr-wrap">
          <div class="qr-frame">
            <img id="qr-img" alt="Kiteon Pairing QR" />
          </div>
          <div class="qr-meta">
            <div class="row" id="qr-meta-pills"></div>
            <div class="field">
              <label for="qr-uri-box" id="t-pair-uri-label">Pairing URI</label>
              <div class="code-box" id="qr-uri-box">...</div>
              <div class="row">
                <button class="btn btn-sm" id="btn-copy-uri" type="button">Copy Pairing URI</button>
                <button class="btn btn-sm hidden" id="btn-copy-relay-url" type="button">Copy Client Relay URL</button>
              </div>
            </div>
            <div class="field">
              <label for="host-name-input" id="t-host-name-label">Host Display Name</label>
              <div class="row">
                <input class="input" id="host-name-input" type="text" maxlength="128" />
                <button class="btn btn-sm" id="btn-save-host-name" type="button">Save Name</button>
              </div>
            </div>
          </div>
        </div>
      </div>

      <div class="card">
        <div class="row-between">
          <div>
            <h2 id="t-devices-title">Connected &amp; Paired Devices</h2>
            <div class="muted" id="t-devices-desc">Revoking a device removes its Ed25519 trust entry and immediately disconnects active sessions.</div>
          </div>
          <button class="btn btn-sm" id="btn-refresh-devices" type="button">Refresh</button>
        </div>
        <div id="devices-list"></div>
      </div>

      <div class="card hidden" id="adv-shortcuts-card">
        <h2 id="t-adv-sc-title">Desktop Shortcut &amp; Auto-Start</h2>
        <div class="muted" id="t-adv-sc-desc">Keep Kiteon one click away on Windows without opening bundle folders.</div>
        <label class="checkbox-row">
          <input type="checkbox" id="adv-chk-desktop" />
          <span id="t-adv-sc-desktop">Create Desktop Shortcut (Kiteon)</span>
        </label>
        <label class="checkbox-row">
          <input type="checkbox" id="adv-chk-autostart" />
          <span id="t-adv-sc-autostart">Start quietly in system tray at Windows login</span>
        </label>
      </div>
    </section>

    <section class="panel" id="panel-backend">
      <div class="card">
        <div class="row-between">
          <div>
            <h2 id="t-disc-title">Local Host &amp; Engine Auto-Discovery</h2>
            <div class="muted" id="t-disc-desc">Scans official local CLI executables on PATH and loopback Paseo reachability (zero reverse engineering).</div>
          </div>
          <button class="btn btn-sm" id="btn-rescan-local" type="button">Rescan Local Hosts</button>
        </div>
        <div id="discovery-list"></div>
      </div>

      <div class="card">
        <div class="row-between">
          <h2 id="t-backend-title">Active Connectors &amp; Hot Switching</h2>
          <span class="pill pill-info hidden" id="multi-backend-pill">Multi-Backend Hub</span>
        </div>
        <div class="notice" id="t-identity-note">Enable one or multiple connectors simultaneously. All changes reuse the exact same Ed25519 host identity — paired phones reconnect automatically with zero re-pairing.</div>
        <div class="backend-choice">
          <button class="choice-card" id="choice-acp" type="button" aria-pressed="true">
            <div class="row-between">
              <strong id="t-choice-acp-title">Native ACP Host</strong>
              <span class="pill pill-neutral" id="t-choice-acp-tag">Headless Local Host</span>
            </div>
            <div class="small" id="t-choice-acp-desc">Runs standard stdio ACP CLIs (agy acp, zcode-acp, or custom ACP commands) directly on your repo.</div>
          </button>
          <button class="choice-card" id="choice-paseo" type="button" aria-pressed="false">
            <div class="row-between">
              <strong id="t-choice-paseo-title">Paseo Desktop Bridge</strong>
              <span class="pill pill-ok" id="t-choice-paseo-tag">Live Desktop Continuity</span>
            </div>
            <div class="small" id="t-choice-paseo-desc">Bridges your running local Paseo daemon over official @getpaseo/client for shared desk &harr; mobile sessions.</div>
          </button>
          <button class="choice-card" id="choice-opencode" type="button" aria-pressed="false">
            <div class="row-between">
              <strong id="t-choice-opencode-title">OpenCode Server Bridge</strong>
              <span class="pill pill-ok" id="t-choice-opencode-tag">Live Desktop Continuity</span>
            </div>
            <div class="small" id="t-choice-opencode-desc">Bridges your local opencode serve HTTP REST + SSE server (MIT) for shared desktop &harr; mobile sessions.</div>
          </button>
          <button class="choice-card" id="choice-qwen" type="button" aria-pressed="false">
            <div class="row-between">
              <strong id="t-choice-qwen-title">Qwen Code Server Bridge</strong>
              <span class="pill pill-ok" id="t-choice-qwen-tag">Live Desktop Continuity</span>
            </div>
            <div class="small" id="t-choice-qwen-desc">Bridges your local qwen serve HTTP/SSE server (Apache-2.0) for shared Web Shell &harr; mobile sessions.</div>
          </button>
          <button class="choice-card" id="choice-orca" type="button" aria-pressed="false">
            <div class="row-between">
              <strong id="t-choice-orca-title">Orca Desktop Bridge</strong>
              <span class="pill pill-ok" id="t-choice-orca-tag">Live Desktop Continuity</span>
            </div>
            <div class="small" id="t-choice-orca-desc">Bridges structured Orca sessions over paired E2EE v2 WebSocket with zero private files.</div>
          </button>
        </div>

        <div id="paseo-settings" class="hidden">
          <div class="field">
            <label for="paseo-url-input" id="t-paseo-url">Paseo WebSocket URL</label>
            <input class="input mono" id="paseo-url-input" type="text" placeholder="ws://127.0.0.1:6767/ws" />
          </div>
          <div class="field">
            <label for="paseo-pass-input" id="t-paseo-pass">Paseo Password (Optional)</label>
            <div class="row">
              <input class="input mono" id="paseo-pass-input" type="password" autocomplete="off" />
              <button class="btn btn-sm" id="btn-clear-paseo-pass" type="button">Clear Saved</button>
            </div>
            <div class="small" id="paseo-pass-status"></div>
          </div>
          <label class="checkbox-row">
            <input type="checkbox" id="paseo-insecure-check" />
            <span id="t-paseo-insecure">Allow non-loopback ws:// Paseo URL (not recommended)</span>
          </label>
        </div>

        <div id="opencode-settings" class="hidden">
          <div class="field">
            <label for="opencode-url-input" id="t-opencode-url">OpenCode Server URL</label>
            <input class="input mono" id="opencode-url-input" type="text" placeholder="http://127.0.0.1:4096" />
          </div>
          <div class="field">
            <label for="opencode-user-input" id="t-opencode-user">OpenCode Username (Optional, default: opencode)</label>
            <input class="input mono" id="opencode-user-input" type="text" placeholder="opencode" />
          </div>
          <div class="field">
            <label for="opencode-pass-input" id="t-opencode-pass">OpenCode Server Password (Optional)</label>
            <div class="row">
              <input class="input mono" id="opencode-pass-input" type="password" autocomplete="off" />
              <button class="btn btn-sm" id="btn-clear-opencode-pass" type="button">Clear Saved</button>
            </div>
            <div class="small" id="opencode-pass-status"></div>
          </div>
          <label class="checkbox-row">
            <input type="checkbox" id="opencode-managed-check" />
            <span id="t-opencode-managed">Auto-start &amp; manage local opencode serve on 127.0.0.1 (reuses existing server if already running)</span>
          </label>
          <label class="checkbox-row">
            <input type="checkbox" id="opencode-insecure-check" />
            <span id="t-opencode-insecure">Allow non-loopback http:// OpenCode URL (not recommended)</span>
          </label>
        </div>

        <div id="qwen-settings" class="hidden">
          <div class="field">
            <label for="qwen-url-input" id="t-qwen-url">Qwen Code Server URL</label>
            <input class="input mono" id="qwen-url-input" type="text" placeholder="http://127.0.0.1:4170" />
          </div>
          <div class="field">
            <label for="qwen-token-input" id="t-qwen-token">Qwen Server Bearer Token (Optional)</label>
            <div class="row">
              <input class="input mono" id="qwen-token-input" type="password" autocomplete="off" />
              <button class="btn btn-sm" id="btn-clear-qwen-token" type="button">Clear Saved</button>
            </div>
            <div class="small" id="qwen-token-status"></div>
          </div>
          <label class="checkbox-row">
            <input type="checkbox" id="qwen-managed-check" />
            <span id="t-qwen-managed">Auto-start &amp; manage local qwen serve on 127.0.0.1 (reuses existing server if already running)</span>
          </label>
          <label class="checkbox-row">
            <input type="checkbox" id="qwen-insecure-check" />
            <span id="t-qwen-insecure">Allow non-loopback http:// Qwen Server URL (not recommended)</span>
          </label>
        </div>

        <div id="orca-settings" class="hidden">
          <div id="orca-pairing-panel"></div>
        </div>

        <div id="acp-settings">
          <div class="grid-2">
            <div>
              <h3 id="t-builtin-engines">Gate-0 Verified Built-in Engines</h3>
              <label class="checkbox-row">
                <input type="checkbox" id="acp-enable-agy" />
                <span>Antigravity (agy) — <span class="pill pill-ok">Gate-0 Verified</span></span>
              </label>
              <div class="field">
                <label for="acp-agy-cmd" id="t-agy-cmd">agy executable / path</label>
                <input class="input mono" id="acp-agy-cmd" type="text" placeholder="agy" />
              </div>
              <label class="checkbox-row">
                <input type="checkbox" id="acp-enable-zcode" />
                <span>ZCode (zcode-acp) — <span class="pill pill-ok">Gate-0 Verified</span></span>
              </label>
              <div class="field">
                <label for="acp-default-engine" id="t-default-engine">Default Engine</label>
                <select class="select" id="acp-default-engine"></select>
              </div>
            </div>
            <div>
              <h3 id="t-custom-engines">Custom Standard ACP Engines</h3>
              <div class="small" id="t-custom-engines-note">Custom ACP CLIs and community presets are clearly distinguished from Gate-0 verified engines in the capability card.</div>
              <div class="row" id="preset-buttons"></div>
              <div id="custom-engines-list"></div>
              <div class="list-item">
                <div class="field">
                  <label for="new-eng-id" id="t-new-eng-id">Engine ID (a-z, 0-9, -, _)</label>
                  <input class="input mono" id="new-eng-id" type="text" placeholder="my-acp" />
                </div>
                <div class="field">
                  <label for="new-eng-name" id="t-new-eng-name">Display Name</label>
                  <input class="input" id="new-eng-name" type="text" placeholder="My Custom ACP CLI" />
                </div>
                <div class="field">
                  <label for="new-eng-cmd" id="t-new-eng-cmd">Executable Command</label>
                  <input class="input mono" id="new-eng-cmd" type="text" placeholder="my-agent-acp" />
                </div>
                <div class="field">
                  <label for="new-eng-args" id="t-new-eng-args">Arguments (space-separated, optional)</label>
                  <input class="input mono" id="new-eng-args" type="text" placeholder="acp --stdio" />
                </div>
                <button class="btn btn-sm" id="btn-add-custom-engine" type="button">Add Custom Engine</button>
              </div>
            </div>
          </div>
        </div>

        <div class="row">
          <button class="btn btn-primary" id="btn-save-backend" type="button">Save &amp; Apply Backend</button>
        </div>
      </div>

      <div class="card">
        <div class="row-between">
          <div>
            <h2 id="t-cap-title">Live Backend Capability Card</h2>
            <div class="muted" id="t-cap-subtitle">Rendered directly from runtime getCapabilities() (ADR 0007 single source of truth).</div>
          </div>
          <span class="pill pill-neutral" id="cap-continuity-pill">...</span>
        </div>
        <div id="capability-card-body"></div>
      </div>
    </section>

    <section class="panel" id="panel-relay">
      <div class="card">
        <h2 id="t-relay-title">3-Step Personal Blind Relay Setup</h2>
        <div class="notice" id="t-relay-intro">Connect over 4G/5G cellular with zero developer servers and without occupying your phone's VPN slot. Every frame stays end-to-end encrypted (kiteon-e2ee-v1).</div>

        <div class="step-card">
          <div class="row-between">
            <h3><span class="step-badge">1</span><span id="t-step1-title">Deploy Your Own Zero-Knowledge Relay</span></h3>
            <div class="row">
              <button class="btn btn-sm btn-primary" id="btn-relay-mode-cf" type="button">Cloudflare Workers (Free)</button>
              <button class="btn btn-sm" id="btn-relay-mode-docker" type="button">Docker / VPS</button>
            </div>
          </div>
          <div id="relay-guide-cf">
            <div class="muted" id="t-cf-desc">Run these 3 commands inside packages/relay (works on Cloudflare Workers Free tier with SQLite Durable Objects):</div>
            <div class="code-box" id="cf-commands">cd packages/relay
npx wrangler login
npx wrangler secret put RELAY_ACCESS_TOKEN
npx wrangler deploy</div>
            <button class="btn btn-sm" id="btn-copy-cf" type="button">Copy Commands</button>
          </div>
          <div id="relay-guide-docker" class="hidden">
            <div class="muted" id="t-docker-desc">Start the non-root relay container behind a TLS reverse proxy (Caddy/Nginx) exposing wss://:</div>
            <div class="code-box" id="docker-commands">cd packages/relay
RELAY_ACCESS_TOKEN="replace-with-strong-secret" docker compose up -d --build</div>
            <button class="btn btn-sm" id="btn-copy-docker" type="button">Copy Commands</button>
          </div>
        </div>

        <div class="step-card">
          <h3><span class="step-badge">2</span><span id="t-step2-title">Connect Daemon to Your Relay</span></h3>
          <label class="checkbox-row">
            <input type="checkbox" id="relay-enabled-check" />
            <span id="t-relay-enable-label">Enable outbound Blind Relay uplink</span>
          </label>
          <div class="field">
            <label for="relay-url-input" id="t-relay-url-label">Relay Base URL (wss://...)</label>
            <input class="input mono" id="relay-url-input" type="text" placeholder="wss://kiteon-relay.your-subdomain.workers.dev" />
          </div>
          <div class="field">
            <label for="relay-token-input" id="t-relay-token-label">Relay Access Token (Matches RELAY_ACCESS_TOKEN)</label>
            <div class="row">
              <input class="input mono" id="relay-token-input" type="password" autocomplete="off" />
              <button class="btn btn-sm" id="btn-clear-relay-token" type="button">Clear Saved</button>
            </div>
            <div class="small" id="relay-token-status"></div>
          </div>
          <button class="btn btn-primary" id="btn-save-relay" type="button">Save &amp; Apply Relay</button>
        </div>

        <div class="step-card">
          <div class="row-between">
            <h3><span class="step-badge">3</span><span id="t-step3-title">Live Connectivity Probe &amp; Status</span></h3>
            <button class="btn btn-sm" id="btn-probe-relay" type="button">Test Relay Health</button>
          </div>
          <div id="relay-status-box"></div>
          <div id="relay-probe-result"></div>
        </div>
      </div>
    </section>

    <section class="panel" id="panel-diagnostics">
      <div class="card">
        <div class="row-between">
          <div>
            <h2 id="t-diag-title">Host Diagnostics &amp; Redacted Logs</h2>
            <div class="muted" id="t-diag-desc">Pairing tokens, relay access tokens, and passwords are automatically scrubbed from log output.</div>
          </div>
          <div class="row">
            <button class="btn btn-sm btn-primary" id="btn-probe-backend" type="button">Probe Engines</button>
            <button class="btn btn-sm" id="btn-refresh-logs" type="button">Refresh Logs</button>
            <button class="btn btn-sm" id="btn-clear-logs" type="button">Clear View</button>
            <button class="btn btn-sm btn-danger" id="btn-quit-daemon" type="button">Quit Daemon</button>
          </div>
        </div>
        <div id="host-meta-box"></div>
        <div class="row-between">
          <div class="row">
            <select class="select" id="log-level-filter">
              <option value="">All Levels</option>
              <option value="info">Info</option>
              <option value="warn">Warn</option>
              <option value="error">Error</option>
            </select>
            <label class="checkbox-row">
              <input type="checkbox" id="log-autorefresh-check" checked />
              <span id="t-auto-refresh">Auto-refresh (5s)</span>
            </label>
          </div>
        </div>
        <div class="log-list" id="logs-viewer"></div>
      </div>
    </section>
    </div>
  </div>

  <div class="toast" id="toast" role="status" aria-live="polite"></div>
  <script src="/console-orca.js"></script>
  <script src="/console.js"></script>
</body>
</html>
`;

export const CONSOLE_LOCKED_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Kiteon Daemon Console — Sign In</title>
  <link rel="icon" type="image/svg+xml" href="/brand.svg" />
  <link rel="stylesheet" href="/console.css" />
</head>
<body>
  <div class="locked-shell">
    <div class="card">
      <div class="brand">
        <img src="/brand.svg" alt="Kiteon" />
        <div>
          <div class="brand-title">Kiteon Daemon Console</div>
          <div class="brand-sub">Loopback session required / 需要本地登录令牌</div>
        </div>
      </div>
      <p class="muted">
        Open this console from the Kiteon system tray, or paste the one-time launch token printed by
        <span class="mono">kiteon-daemon</span>.
      </p>
      <p class="small">
        请通过系统托盘点击“打开控制台”，或粘贴终端中打印的一次性启动令牌。
      </p>
      <form id="unlock-form">
        <div class="field">
          <label for="token-input">One-Time Launch Token / 一次性启动令牌</label>
          <input class="input mono" id="token-input" type="password" autocomplete="off" required />
        </div>
        <div class="row-between">
          <span class="small" id="unlock-error"></span>
          <button class="btn btn-primary" type="submit">Unlock Console / 解锁</button>
        </div>
      </form>
    </div>
  </div>
  <script src="/locked.js"></script>
</body>
</html>
`;
