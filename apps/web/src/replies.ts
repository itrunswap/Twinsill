// WASM checks the envelope. Bind its untyped JSON payload to the pending
// request before handing it to a file operation or desktop control.
function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function count(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

export type DisplayMode = {
  width: number;
  height: number;
  refresh_millihz: number;
};

// Keep these bounds in sync with nexdesk_platform::DisplayMode::valid.
export function validMode(value: unknown): value is DisplayMode {
  return (
    record(value) &&
    count(value.width) &&
    value.width >= 320 &&
    value.width <= 8192 &&
    count(value.height) &&
    value.height >= 200 &&
    value.height <= 8192 &&
    value.width * value.height <= 8192 * 4320 &&
    count(value.refresh_millihz) &&
    value.refresh_millihz <= 500_000
  );
}

export function sameMode(a: DisplayMode, b: DisplayMode) {
  return (
    a.width === b.width &&
    a.height === b.height &&
    a.refresh_millihz === b.refresh_millihz
  );
}

type Expected = { display?: unknown; mode?: unknown };

function matchesDisplay(display: unknown, expected: Expected) {
  return (
    typeof display === "string" &&
    display.trim().length > 0 &&
    (expected.display === undefined || display === expected.display)
  );
}

function matchesMode(mode: unknown, expected: Expected) {
  return (
    validMode(mode) &&
    (expected.mode === undefined ||
      (validMode(expected.mode) && sameMode(mode, expected.mode)))
  );
}

function name(value: unknown) {
  return value === null || (typeof value === "string" && value.length > 0);
}

function matches(
  kind: string,
  value: Record<string, unknown>,
  expected: Expected,
) {
  switch (kind) {
    case "list": {
      const page = value.page;
      return (
        value.kind === "page" &&
        record(page) &&
        name(page.next) &&
        (page.omitted === undefined || count(page.omitted)) &&
        Array.isArray(page.entries) &&
        page.entries.every(
          (entry: unknown) =>
            record(entry) &&
            typeof entry.name === "string" &&
            entry.name.length > 0 &&
            (entry.kind === "directory" || entry.kind === "file") &&
            count(entry.size),
        )
      );
    }
    case "directory":
      return value.kind === "directory" && name(value.name);
    case "write_open": {
      const status = value.status;
      return (
        value.kind === "destination" &&
        record(status) &&
        ((status.state === "writing" && count(status.offset)) ||
          (status.state === "complete" && name(status.name)))
      );
    }
    case "read_open": {
      const stamp = value.stamp;
      return (
        value.kind === "source" &&
        record(stamp) &&
        count(stamp.size) &&
        Array.isArray(stamp.sha256) &&
        stamp.sha256.length === 32 &&
        stamp.sha256.every((byte: unknown) => count(byte) && byte < 256)
      );
    }
    case "write_block":
      return value.kind === "written" && count(value.offset);
    case "read_block":
      return value.kind === "block" && count(value.offset);
    case "cancel":
      // A late cancellation can race publication on a newer peer.
      if (value.kind === "canceled") return true;
      return value.kind === "complete" && name(value.name);
    case "commit":
      return value.kind === "complete" && name(value.name);
    case "clipboard_write":
    case "text":
      return value.kind === "ok";
    case "clipboard_read":
      return value.kind === "clipboard" && typeof value.text === "string";
    case "quality":
      return value.kind === "quality" && record(value.quality);
    case "modes":
      return (
        value.kind === "modes" &&
        (value.display === undefined ||
          matchesDisplay(value.display, expected)) &&
        (value.current === undefined || validMode(value.current)) &&
        Array.isArray(value.choices) &&
        value.choices.length <= 128 &&
        value.choices.every(validMode)
      );
    case "apply":
      return (
        value.kind === "preview" &&
        count(value.token) &&
        value.token > 0 &&
        count(value.expires_ms) &&
        value.expires_ms > 0 &&
        value.expires_ms <= 15_000 &&
        matchesDisplay(value.display, expected) &&
        matchesMode(value.mode, expected)
      );
    case "confirm":
      return (
        value.kind === "confirmed" &&
        matchesDisplay(value.display, expected) &&
        matchesMode(value.mode, expected)
      );
    case "rollback":
      return value.kind === "restored" && validMode(value.current);
    default:
      return false;
  }
}

export function checkReply(
  kind: string,
  packet: unknown,
  bytes: number,
  expected: Expected = {},
) {
  if (record(packet) && Object.keys(packet).length === 1) {
    if (
      typeof packet.Err === "string" &&
      /^[a-z_]{1,64}$/u.test(packet.Err) &&
      !bytes
    )
      return packet.Err;
    if (
      record(packet.Ok) &&
      (kind === "read_block" || !bytes) &&
      matches(kind, packet.Ok, expected)
    )
      return packet.Ok;
  }
  throw new Error("远端操作回复无效。");
}
