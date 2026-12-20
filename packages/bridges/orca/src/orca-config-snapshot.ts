import { asNumber, asRecord } from "@kiteon/bridge-sdk";
import { ConfigOption, ConfigOptionValue, SessionConfigSnapshot, SlashCommandInfo } from "@kiteon/protocol";
import { OrcaModelOption, OrcaSessionOptionsResult } from "./orca-types.js";

function normalizeModels(raw: unknown): OrcaModelOption[] {
  if (!Array.isArray(raw)) return [];
  const out: OrcaModelOption[] = [];
  const seen = new Set<string>();
  for (const entry of raw) {
    const rec = asRecord(entry);
    if (!rec || typeof rec.id !== "string") continue;
    const id = rec.id.trim();
    if (!id || seen.has(id)) continue;
    seen.add(id);
    const label = typeof rec.label === "string" && rec.label.trim().length > 0 ? rec.label.trim() : id;
    out.push({ ...(rec as unknown as OrcaModelOption), id, label });
  }
  return out;
}

function normalizeEffortOptions(model: OrcaModelOption | undefined): ConfigOptionValue[] {
  if (!model) return [];
  const rawList: unknown[] = [
    ...(Array.isArray(model.efforts) ? model.efforts : []),
    ...(Array.isArray(model.chatEfforts) ? model.chatEfforts : []),
  ];
  const out: ConfigOptionValue[] = [];
  const seen = new Set<string>();
  for (const entry of rawList) {
    if (typeof entry === "string") {
      const value = entry.trim();
      if (!value || seen.has(value)) continue;
      seen.add(value);
      out.push({ value, name: value });
      continue;
    }
    const rec = asRecord(entry);
    if (!rec || typeof rec.value !== "string") continue;
    const value = rec.value.trim();
    if (!value || seen.has(value)) continue;
    seen.add(value);
    const name = typeof rec.label === "string" && rec.label.trim().length > 0 ? rec.label.trim() : value;
    const description = typeof rec.description === "string" && rec.description.trim().length > 0 ? rec.description.trim() : undefined;
    out.push({ value, name, ...(description ? { description } : {}) });
  }
  return out;
}

function normalizeConversationCommands(raw: unknown): SlashCommandInfo[] {
  if (!Array.isArray(raw)) return [];
  const out: SlashCommandInfo[] = [];
  const seen = new Set<string>();
  for (const cmd of raw) {
    if (typeof cmd === "string") {
      const name = cmd.trim();
      if (!name || seen.has(name)) continue;
      seen.add(name);
      out.push({ name });
      continue;
    }
    const rec = asRecord(cmd);
    if (!rec || typeof rec.name !== "string") continue;
    const name = rec.name.trim();
    if (!name || seen.has(name)) continue;
    seen.add(name);
    const description = typeof rec.description === "string" && rec.description.trim().length > 0 ? rec.description.trim() : undefined;
    out.push({ name, ...(description ? { description } : {}) });
  }
  return out;
}

function parseOrcaContextUsage(raw: unknown): { contextUsed?: number; contextSize?: number } {
  const rec = asRecord(raw);
  if (!rec) return {};
  const current = asRecord(rec.current);
  if (current) {
    const windowTokens = asNumber(asRecord(current.window)?.tokens);
    const used = asRecord(current.used);
    if (used) {
      if (used.kind === "report") {
        const usedTokens = asNumber(used.usedTokens);
        const reportedWindow = asNumber(used.windowTokens) ?? windowTokens;
        return {
          ...(usedTokens !== undefined ? { contextUsed: usedTokens } : {}),
          ...(reportedWindow !== undefined ? { contextSize: reportedWindow } : {}),
        };
      }
      if (used.kind === "estimate") {
        const usage = asRecord(used.usage);
        if (usage) {
          const inp = asNumber(usage.inputTokens);
          const cacheCreate = asNumber(usage.cacheCreationInputTokens);
          const cacheRead = asNumber(usage.cacheReadInputTokens);
          if (inp !== undefined || cacheCreate !== undefined || cacheRead !== undefined) {
            return {
              contextUsed: (inp ?? 0) + (cacheCreate ?? 0) + (cacheRead ?? 0),
              ...(windowTokens !== undefined ? { contextSize: windowTokens } : {}),
            };
          }
        }
        return windowTokens !== undefined ? { contextSize: windowTokens } : {};
      }
      if (used.kind === "percentage") {
        const pct = asNumber(used.percentage);
        if (pct !== undefined && windowTokens !== undefined && windowTokens > 0) {
          return {
            contextUsed: Math.round((windowTokens * pct) / 100),
            contextSize: windowTokens,
          };
        }
        return windowTokens !== undefined ? { contextSize: windowTokens } : {};
      }
    }
    if (windowTokens !== undefined) return { contextSize: windowTokens };
  }
  const flatUsed = asNumber(rec.used);
  const flatSize = asNumber(rec.limit) ?? asNumber(rec.window);
  return {
    ...(flatUsed !== undefined ? { contextUsed: flatUsed } : {}),
    ...(flatSize !== undefined ? { contextSize: flatSize } : {}),
  };
}

export function buildSessionConfigSnapshot(
  options: OrcaSessionOptionsResult | null | undefined,
  fallbackModelId?: string,
  catalogModels?: OrcaModelOption[],
): SessionConfigSnapshot {
  const current = options?.current;
  const optModels = normalizeModels(options?.models);
  const models = optModels.length > 0 ? optModels : normalizeModels(catalogModels);
  // Use current.model for selector echo (ignore current.reportedModel).
  const currentModelId = current?.model || fallbackModelId || models.find((m) => m.isDefault)?.id;
  const currentModeId = current?.interactionMode ?? "default";

  const configOptions: ConfigOption[] = [];

  if (models.length > 0) {
    configOptions.push({
      id: "model",
      name: "Model",
      category: "model",
      currentValue: currentModelId ?? models[0]!.id,
      options: models.map((m) => ({
        value: m.id,
        name: m.label || m.id,
        ...(typeof m.description === "string" && m.description.length > 0 ? { description: m.description } : {}),
      })),
    });
  }

  const activeModel = models.find((m) => m.id === currentModelId) ?? models[0];
  const effortOptions = normalizeEffortOptions(activeModel);
  if (effortOptions.length > 0) {
    configOptions.push({
      id: "effort",
      name: "Reasoning Effort",
      category: "thought_level",
      currentValue: current?.effort ?? activeModel?.defaultEffort ?? effortOptions[0]!.value,
      options: effortOptions,
    });
  }

  if (
    current?.interactionMode !== undefined ||
    current?.permissionMode !== undefined ||
    current?.reportedPermissionMode !== undefined
  ) {
    configOptions.push({
      id: "interactionMode",
      name: "Interaction Mode",
      category: "plan",
      currentValue: current?.interactionMode ?? "default",
      options: [
        { value: "default", name: "Default" },
        { value: "plan", name: "Plan" },
      ],
    });
  }

  const basePermissionModes: Array<{ value: string; name: string }> = [
    { value: "ask", name: "Ask" },
    { value: "accept-edits", name: "Accept edits" },
    { value: "auto", name: "Auto" },
    { value: "full-access", name: "Full access" },
    { value: "own", name: "Own" },
  ];
  if (current?.permissionMode !== undefined || current?.reportedPermissionMode !== undefined) {
    const activePerm = current?.permissionMode ?? "ask";
    const optionsList = basePermissionModes.some((m) => m.value === activePerm)
      ? basePermissionModes
      : [...basePermissionModes, { value: activePerm, name: activePerm }];
    const reported = current?.reportedPermissionMode;
    configOptions.push({
      id: "permission_mode",
      name: reported ? `Permission (${reported})` : "Permission",
      category: "permission",
      currentValue: activePerm,
      options: optionsList,
    });
  }

  if (activeModel?.supportsFastMode) {
    const isFastOn = current?.fastMode === true || current?.fastModeState === "on";
    configOptions.push({
      id: "fast_mode",
      name: "Fast Mode",
      category: "mode",
      currentValue: isFastOn ? "on" : "off",
      options: [
        { value: "off", name: "Off" },
        { value: "on", name: "On" },
      ],
    });
  }

  const availableCommands: SlashCommandInfo[] = normalizeConversationCommands(options?.conversationCommands);
  const ctxUsage = parseOrcaContextUsage(options?.contextUsage);

  return {
    ...(currentModelId ? { currentModelId } : {}),
    currentModeId,
    configOptions,
    availableCommands,
    ...(ctxUsage.contextUsed !== undefined ? { contextUsed: ctxUsage.contextUsed } : {}),
    ...(ctxUsage.contextSize !== undefined ? { contextSize: ctxUsage.contextSize } : {}),
  };
}
