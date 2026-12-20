/**
 * Unit tests for bridge/calls.ts base64 decoding. Pure functions — no DOM/host.
 * Run with `bun test src`.
 */
import { describe, expect, test } from "bun:test";
import { b64ToBytes } from "./calls";

/** Chunked btoa helper, same as `bytesToB64` on the drop path in main.ts. */
function encode(bytes: Uint8Array): string {
  let bin = "";
  const CHUNK = 0x8000;
  for (let i = 0; i < bytes.length; i += CHUNK) {
    bin += String.fromCharCode(...bytes.subarray(i, i + CHUNK));
  }
  return btoa(bin);
}

/** Minimal `bun:test` typings here only expose toBe/toEqual. */
function throws(fn: () => unknown, message: string): void {
  let err = "";
  try {
    fn();
  } catch (e) {
    err = String(e);
  }
  expect(err.includes(message)).toBe(true);
}

describe("b64ToBytes", () => {
  test("round-trips sizes with and without padding", () => {
    // 1 → "==", 2 → "=", 4096 → "=="; 0x8001 crosses the encoder's chunk.
    for (const n of [1, 2, 3, 4096, 0x8001]) {
      const bytes = new Uint8Array(n).map((_, i) => i & 0xff);
      expect(b64ToBytes(encode(bytes))).toEqual(bytes);
    }
  });

  test("rejects a wrong-length payload", () => {
    throws(() => b64ToBytes("abc"), "invalid base64");
  });

  test("atob fallback rejects an embedded invalid character", () => {
    const u8 = Uint8Array as unknown as { fromBase64?: unknown };
    const saved = u8.fromBase64;
    u8.fromBase64 = undefined;
    try {
      throws(() => b64ToBytes("YW!jZGVm"), "b64ToBytes: invalid base64 payload");
    } finally {
      u8.fromBase64 = saved;
    }
  });
});
