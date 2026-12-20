import { asNumber, asRecord } from "@kiteon/bridge-sdk";
import { ConfigOption, SessionConfigSnapshot, SlashCommandInfo } from "@kiteon/protocol";
import { OrcaModelOption, OrcaSessionOptionsResult } from "./orca-types.js";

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
  const models = options?.models && options.models.length > 0 ? options.models : (catalogModels ?? []);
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
        ...(m.description ? { description: m.description } : {}),
      })),
    });
  }

  const activeModel = models.find((m) => m.id === currentModelId) ?? models[0];
  const efforts = activeModel?.efforts ?? activeModel?.chatEfforts ?? [];
  if (efforts.length > 0) {
    configOptions.push({
      id: "effort",
      name: "Reasoning Effort",
      category: "thought_level",
      currentValue: current?.effort ?? activeModel?.defaultEffort ?? efforts[0]!.value,
      options: efforts.map((e) => ({
        value: e.value,
        name: e.label || e.value,
        ...(e.description ? { description: e.description } : {}),
      })),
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

  const availableCommands: SlashCommandInfo[] = (options?.conversationCommands ?? []).map((cmd) => ({
    name: cmd.name,
    ...(cmd.description ? { description: cmd.description } : {}),
  }));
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
