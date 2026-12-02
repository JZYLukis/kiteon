import os from "node:os";
import { renderSVG, renderUnicodeCompact } from "uqr";

export interface RankedLanAddress {
  address: string;
  interfaceName: string;
  isVirtual: boolean;
  score: number;
}

const VIRTUAL_IFACE_RE =
  /(?:^|[\s_-])(?:vethernet|wsl|docker\d*|br-[0-9a-f]+|br\d+|virbr\d*|vbox(?:net)?\d*|vmware|vmnet\d*|utun\d*|tun\d*|tap\d*|tailscale\d*|wg\d*|zt[a-z0-9]+|zerotier|veth\w*|cni\d*|flannel\w*|podman\d*|hamachi|npcap|hyper-v|virtualbox|virtual|loopback)(?:$|[\s_(-])/i;

const PHYSICAL_LAN_IFACE_RE = /(?:wi-?fi|wlan\d*|en\d+|enp\d+|eno\d+|ens\d+|wlp\d+|wlo\d+|eth\d+|ethernet|wireless)/i;

function isLinkLocalIpv4(addr: string): boolean {
  return addr.startsWith("169.254.");
}

function isCgnatIpv4(addr: string): boolean {
  const parts = addr.split(".");
  if (parts.length !== 4) return false;
  const first = Number(parts[0]);
  const second = Number(parts[1]);
  return first === 100 && second >= 64 && second <= 127;
}

function isRfc1918Ipv4(addr: string): { privateLan: boolean; rank: number } {
  const parts = addr.split(".");
  if (parts.length !== 4) return { privateLan: false, rank: 0 };
  const a = Number(parts[0]);
  const b = Number(parts[1]);
  if (a === 192 && b === 168) return { privateLan: true, rank: 30 };
  if (a === 10) return { privateLan: true, rank: 20 };
  if (a === 172 && b >= 16 && b <= 31) return { privateLan: true, rank: 10 };
  return { privateLan: false, rank: 0 };
}

/**
 * Ranks local non-internal IPv4 interfaces so real home/office LAN adapters
 * (Wi-Fi / Ethernet RFC1918) appear ahead of WSL, Docker, Hyper-V, VMware,
 * VirtualBox, Tailscale CGNAT, and APIPA link-local interfaces.
 */
export function rankLanAddresses(
  ifaces: NodeJS.Dict<os.NetworkInterfaceInfo[]> = os.networkInterfaces(),
): RankedLanAddress[] {
  const bestByAddress = new Map<string, RankedLanAddress>();

  for (const [interfaceName, entries] of Object.entries(ifaces)) {
    if (!entries) continue;
    for (const info of entries) {
      if (info.family !== "IPv4" || info.internal) continue;
      const address = info.address;
      const linkLocal = isLinkLocalIpv4(address);
      const cgnat = isCgnatIpv4(address);
      const virtualName = VIRTUAL_IFACE_RE.test(interfaceName);
      const isVirtual = virtualName || linkLocal || cgnat;
      const rfc = isRfc1918Ipv4(address);

      let score = 0;
      if (!isVirtual) score += 100;
      if (rfc.privateLan) score += rfc.rank;
      if (!virtualName && PHYSICAL_LAN_IFACE_RE.test(interfaceName)) score += 15;
      if (cgnat) score -= 20;
      if (linkLocal) score -= 60;

      const candidate: RankedLanAddress = { address, interfaceName, isVirtual, score };
      const existing = bestByAddress.get(address);
      if (!existing || candidate.score > existing.score) {
        bestByAddress.set(address, candidate);
      }
    }
  }

  return Array.from(bestByAddress.values()).sort((a, b) => {
    if (b.score !== a.score) return b.score - a.score;
    return a.address.localeCompare(b.address);
  });
}

/**
 * Renders a compact Unicode half-block QR code suitable for dark or light
 * terminals without introducing native or heavy dependencies.
 */
export function renderPairingQr(
  uri: string,
  options: { invert?: boolean; border?: number } = {},
): string {
  return renderUnicodeCompact(uri, {
    ecc: "L",
    border: options.border ?? 2,
    invert: options.invert ?? true,
  });
}

/**
 * Renders a crisp vector SVG QR code for the local management console without
 * external assets or inline data-URI dependencies.
 */
export function renderPairingQrSvg(
  uri: string,
  options: { border?: number; pixelSize?: number; blackColor?: string; whiteColor?: string } = {},
): string {
  return renderSVG(uri, {
    ecc: "L",
    border: options.border ?? 2,
    pixelSize: options.pixelSize ?? 8,
    blackColor: options.blackColor ?? "#0F172A",
    whiteColor: options.whiteColor ?? "#FFFFFF",
  });
}
