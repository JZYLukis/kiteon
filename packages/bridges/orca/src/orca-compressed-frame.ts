import zlib from "node:zlib";

export const ORCA_COMPRESSED_FRAME_MAGIC = 0x7a;
export const ORCA_COMPRESSED_FRAME_HEADER_BYTES = 6;
export const ORCA_COMPRESSED_PAYLOAD_KIND_TEXT = 1;
export const MAX_DECOMPRESSED_FRAME_BYTES = 8 * 1024 * 1024 + 64;

/**
 * Decodes an Orca E2EE v2 decrypted payload, handling the 6-byte compressed
 * frame header (`0x7a` | `payloadKind(1B)` | `inflatedByteLength(uint32 LE)` | gzip).
 *
 * Aligns strictly with `paired-e2ee-compressed-frame.ts:20-104`.
 */
export function decodePossiblyCompressedOrcaPayload(
  plaintext: Uint8Array,
  isBinary: boolean,
  maxOutputLength = MAX_DECOMPRESSED_FRAME_BYTES,
): string {
  if (isBinary && plaintext.byteLength >= 1 && plaintext[0] === ORCA_COMPRESSED_FRAME_MAGIC) {
    if (plaintext.byteLength < ORCA_COMPRESSED_FRAME_HEADER_BYTES) {
      throw new Error(
        `Malformed compressed Orca frame: expected at least ${ORCA_COMPRESSED_FRAME_HEADER_BYTES} bytes, got ${plaintext.byteLength}`,
      );
    }
    const payloadKind = plaintext[1];
    if (payloadKind !== ORCA_COMPRESSED_PAYLOAD_KIND_TEXT) {
      throw new Error(`Unsupported compressed Orca frame payloadKind: ${String(payloadKind)}`);
    }
    const view = new DataView(plaintext.buffer, plaintext.byteOffset, plaintext.byteLength);
    const inflatedByteLength = view.getUint32(2, true);
    if (!Number.isFinite(inflatedByteLength) || inflatedByteLength > maxOutputLength) {
      throw new Error(
        `Compressed Orca frame declared inflated length ${inflatedByteLength} exceeds limit ${maxOutputLength}`,
      );
    }
    const decompressed = zlib.gunzipSync(plaintext.subarray(ORCA_COMPRESSED_FRAME_HEADER_BYTES), {
      maxOutputLength: inflatedByteLength + 1,
    });
    if (decompressed.byteLength !== inflatedByteLength) {
      throw new Error(
        `Compressed Orca frame length mismatch: expected ${inflatedByteLength} bytes, got ${decompressed.byteLength}`,
      );
    }
    return decompressed.toString("utf8");
  }
  return Buffer.from(plaintext.buffer, plaintext.byteOffset, plaintext.byteLength).toString("utf8");
}
