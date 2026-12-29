// Only complete display sequences reach xterm. In particular, xterm's onData
// also carries automatic replies to host queries. Never forward such queries
// to its parser, even if they span output packets.
function displayCsi(sequence: string) {
  if (/^[\d;:]*[@A-HIJKLMPSTXZ`abdefgmrsu]$/u.test(sequence)) {
    return sequence
      .slice(0, -1)
      .split(/[;:]/u)
      .every((p) => Number(p) <= 4096);
  }
  // Cursor, wrapping, alternate screen and bracketed paste. Exclude focus
  // reporting, window operations, mouse tracking and mode queries.
  return (
    /^(?:\?(?:1|6|7|12|25|47|1047|1048|1049|2004)|4|20)[hl]$/u.test(sequence) ||
    /^\d? q$/u.test(sequence)
  );
}

export class TerminalOutput {
  private readonly decoder = new TextDecoder();
  private state: "text" | "esc" | "charset" | "csi" | "skip" | "string" | "st" =
    "text";
  private sequence = "";

  write(bytes: Uint8Array): string {
    let result = "";
    for (const c of this.decoder.decode(bytes, { stream: true })) {
      if (this.state === "string" || this.state === "st") {
        // Consume OSC, DCS, SOS, PM and APC without ever buffering the body.
        if (c === "\x07" || c === "\x9c" || (this.state === "st" && c === "\\"))
          this.state = "text";
        else this.state = c === "\x1b" ? "st" : "string";
        continue;
      }
      if (c === "\x1b") {
        this.state = "esc";
      } else if ("\x90\x98\x9d\x9e\x9f".includes(c)) {
        this.state = "string";
      } else if (c === "\x9b" || (this.state === "esc" && c === "[")) {
        this.sequence = "";
        this.state = "csi";
      } else if (this.state === "esc") {
        if ("]PX^_".includes(c)) this.state = "string";
        else if ("()*+".includes(c)) {
          this.sequence = c;
          this.state = "charset";
        } else {
          if ("78DEHM=>c".includes(c)) result += "\x1b" + c;
          this.state = "text";
        }
      } else if (this.state === "charset") {
        if ("0AB".includes(c)) result += "\x1b" + this.sequence + c;
        this.state = "text";
      } else if (this.state === "csi" || this.state === "skip") {
        if (c >= "@" && c <= "~") {
          if (this.state === "csi" && displayCsi(this.sequence + c))
            result += "\x1b[" + this.sequence + c;
          this.state = "text";
        } else if (c < " " || c > "?" || this.sequence.length >= 96) {
          this.state = "skip";
        } else if (this.state !== "skip") this.sequence += c;
      } else if (
        (c >= " " && (c < "\x7f" || c > "\x9f")) ||
        "\b\t\n\r\x0e\x0f".includes(c)
      ) {
        result += c;
      }
    }
    return result;
  }
}
