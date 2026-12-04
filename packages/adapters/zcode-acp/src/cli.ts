#!/usr/bin/env node
import { StdioAcpServer } from "@kiteon/adapter-sdk";
import { ZCodeAcpAdapter, ZCodeAcpAdapterOptions } from "./adapter.js";
import { ZCODE_AVAILABLE_MODES } from "./translator.js";

function requireFlagValue(argv: string[], index: number, flag: string): string {
  const val = argv[index + 1];
  if (!val || val.startsWith("--")) {
    throw new Error(`Missing value for ${flag}`);
  }
  return val;
}

function parseCliArgs(argv: string[]): { options: ZCodeAcpAdapterOptions; debug: boolean; help: boolean; version: boolean } {
  const options: ZCodeAcpAdapterOptions = {};
  let debug = false;
  let help = false;
  let version = false;

  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i]!;
    if (flag === "--help" || flag === "-h") {
      help = true;
    } else if (flag === "--version" || flag === "-v") {
      version = true;
    } else if (flag === "--debug") {
      debug = true;
    } else if (flag === "--zcode-cli") {
      options.zcodeCliPath = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--builtin-provider-config") {
      options.builtinProviderConfigFile = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--provider-config") {
      options.providerConfigFile = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--zcode-data-dir") {
      options.zcodeDataDir = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--surface") {
      const surface = requireFlagValue(argv, i, flag);
      if (surface !== "desktop" && surface !== "terminal") {
        throw new Error(`Invalid --surface value "${surface}" (expected "desktop" or "terminal")`);
      }
      options.surface = surface;
      i += 1;
    } else if (flag === "--reply-language") {
      options.replyLanguage = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--default-mode") {
      const mode = requireFlagValue(argv, i, flag);
      if (!ZCODE_AVAILABLE_MODES.some((m) => m.id === mode)) {
        throw new Error(
          `Invalid --default-mode value "${mode}" (expected one of: ${ZCODE_AVAILABLE_MODES.map((m) => m.id).join(", ")})`,
        );
      }
      options.defaultMode = mode;
      i += 1;
    } else {
      throw new Error(`Unknown option: ${flag} (run with --help for usage)`);
    }
  }

  return { options, debug, help, version };
}

function main(): void {
  let parsed: ReturnType<typeof parseCliArgs>;
  try {
    parsed = parseCliArgs(process.argv.slice(2));
  } catch (err) {
    process.stderr.write(`[zcode-acp] ${err instanceof Error ? err.message : String(err)}\n`);
    process.exit(2);
  }
  const { options, debug, help, version } = parsed;
  if (help) {
    process.stderr.write(
      [
        "zcode-acp — Standalone standard stdio ACP server for local zcode app-server",
        "",
        "Usage: zcode-acp [options]",
        "",
        "Options:",
        "  --zcode-cli <path>                 Path to zcode executable or zcode.cjs",
        "  --builtin-provider-config <path>   Path to zcode-builtin.json",
        "  --provider-config <path>           Optional custom provider config file",
        "  --zcode-data-dir <path>            Optional ZCode data directory (default: ~/.zcode)",
        "  --surface <desktop|terminal>       App-server surface (default: desktop)",
        "  --reply-language <lang>            Reply language preference (default: auto)",
        "  --default-mode <mode>              Optional initial mode (build|edit|plan|guarded|yolo|auto)",
        "  --debug                            Print diagnostic logs to stderr",
        "  -v, --version                      Print version",
        "  -h, --help                         Show help",
        "",
      ].join("\n"),
    );
    process.exit(0);
  }
  if (version) {
    process.stderr.write("zcode-acp 1.0.1\n");
    process.exit(0);
  }

  const adapter = new ZCodeAcpAdapter(options);
  const server = new StdioAcpServer(adapter, {
    debug,
    manageProcessSignals: true,
  });
  server.start();
}

main();
