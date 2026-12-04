/**
 * Focused unit tests for the job-gate mirror (jobs.ts): claim/release
 * lifecycle, cancelling flag, change notifications, the shared job session
 * (generation/timeout/cancel) and the neutral cancelled-error matcher.
 * Run with `bun test` (no extra dependencies).
 */
import { describe, expect, test } from "bun:test";
import {
  claimJob,
  createJobSession,
  getJob,
  isCancelledError,
  isJobBusy,
  jobLabelKey,
  onJobChange,
  releaseJob,
  setJobCancelling,
} from "./jobs";
import type { JobKind, JobState } from "./jobs";

const KINDS: JobKind[] = ["optimize", "lods", "encode", "apply", "export"];

function reset(): void {
  for (const kind of KINDS) releaseJob(kind);
}

describe("job mirror lifecycle", () => {
  test("starts free", () => {
    reset();
    expect(getJob()).toEqual({ kind: null, cancelling: false });
    expect(isJobBusy()).toBe(false);
  });

  test("claim takes the gate, second claim fails", () => {
    reset();
    expect(claimJob("optimize")).toBe(true);
    expect(getJob().kind).toBe("optimize");
    expect(isJobBusy()).toBe(true);
    expect(claimJob("encode")).toBe(false);
    expect(getJob().kind).toBe("optimize");
    releaseJob("optimize");
    expect(isJobBusy()).toBe(false);
  });

  test("only the owner can release (stale releases ignored)", () => {
    reset();
    expect(claimJob("lods")).toBe(true);
    releaseJob("encode");
    expect(getJob().kind).toBe("lods");
    setJobCancelling("encode", true);
    expect(getJob().cancelling).toBe(false);
    releaseJob("lods");
    expect(getJob().kind).toBe(null);
  });

  test("cancelling flag is owner-scoped and resets on release", () => {
    reset();
    expect(claimJob("apply")).toBe(true);
    setJobCancelling("apply", true);
    expect(getJob()).toEqual({ kind: "apply", cancelling: true });
    setJobCancelling("apply", true); // idempotent
    releaseJob("apply");
    expect(getJob()).toEqual({ kind: null, cancelling: false });
  });

  test("export participates in the same gate", () => {
    reset();
    expect(claimJob("export")).toBe(true);
    expect(claimJob("optimize")).toBe(false);
    expect(jobLabelKey("export")).toBe("job.export");
    releaseJob("export");
    expect(claimJob("optimize")).toBe(true);
    releaseJob("optimize");
  });

  test("listeners see every transition", () => {
    reset();
    const seen: JobState[] = [];
    const off = onJobChange((state) => seen.push(state));
    claimJob("encode");
    setJobCancelling("encode", true);
    releaseJob("encode");
    off();
    claimJob("optimize"); // after unsubscribe: no record
    releaseJob("optimize");
    expect(seen).toEqual([
      { kind: "encode", cancelling: false },
      { kind: "encode", cancelling: true },
      { kind: null, cancelling: false },
    ]);
  });

  test("snapshot is a copy", () => {
    reset();
    expect(claimJob("optimize")).toBe(true);
    const snap = getJob();
    snap.kind = null;
    expect(getJob().kind).toBe("optimize");
    releaseJob("optimize");
  });
});

describe("createJobSession", () => {
  test("claim + generation + release mirror the shared gate", () => {
    reset();
    const session = createJobSession();
    const token = session.begin("optimize");
    if (token === null) throw new Error("begin failed");
    expect(session.check(token)).toBe(true);
    expect(session.begin("encode")).toBe(null);
    expect(session.check(token - 1)).toBe(false);
    session.end("optimize");
    expect(getJob().kind).toBe(null);
  });

  test("bump invalidates replies without freeing the gate", () => {
    reset();
    const session = createJobSession();
    const token = session.begin("encode");
    if (token === null) throw new Error("begin failed");
    session.bump();
    expect(session.check(token)).toBe(false);
    expect(getJob().kind).toBe("encode");
    session.end("encode");
  });

  test("cancel sets/clears the flag only while the owner is active", async () => {
    reset();
    const session = createJobSession();
    const token = session.begin("apply");
    if (token === null) throw new Error("begin failed");
    const refused = await session.requestCancel("apply", token, async () => false);
    expect(refused).toEqual({ accepted: false, failed: false, active: true });
    expect(getJob().cancelling).toBe(false);
    const accepted = await session.requestCancel("apply", token, async () => true);
    expect(accepted.accepted).toBe(true);
    expect(getJob().cancelling).toBe(true);
    session.end("apply");
  });

  test("cancel RPC failure is reported without dropping the gate", async () => {
    reset();
    const session = createJobSession();
    const token = session.begin("lods");
    if (token === null) throw new Error("begin failed");
    const errors: unknown[] = [];
    const result = await session.requestCancel(
      "lods",
      token,
      async () => {
        throw new Error("cancel failed");
      },
      (err) => errors.push(err),
    );
    expect(result).toEqual({ accepted: false, failed: true, active: true });
    expect(errors.length).toBe(1);
    expect(getJob().kind).toBe("lods");
    session.end("lods");
  });

  test("timeout re-arms only for the current generation", async () => {
    reset();
    const session = createJobSession(5);
    const token = session.begin("optimize");
    if (token === null) throw new Error("begin failed");
    let ticks = 0;
    session.armTimeout(token, () => ticks++);
    await new Promise((resolve) => setTimeout(resolve, 18));
    expect(ticks > 0).toBe(true);
    session.bump();
    const before = ticks;
    await new Promise((resolve) => setTimeout(resolve, 12));
    expect(ticks).toBe(before);
    session.clearTimeout();
    session.end("optimize");
  });
});

describe("isCancelledError", () => {
  test("matches the backend Cancelled terminal event", () => {
    expect(isCancelledError("Cancelled")).toBe(true);
    expect(isCancelledError(new Error("Cancelled"))).toBe(true);
    expect(isCancelledError("ok: false, error: cancelled by user")).toBe(true);
  });

  test("rejects real failures and busy signals", () => {
    expect(isCancelledError("optimize failed: out of memory")).toBe(false);
    expect(isCancelledError("optimize already running")).toBe(false);
    expect(isCancelledError('{"error":"busy"}')).toBe(false);
    expect(isCancelledError("")).toBe(false);
    expect(isCancelledError(null)).toBe(false);
    expect(isCancelledError(undefined)).toBe(false);
  });
});
