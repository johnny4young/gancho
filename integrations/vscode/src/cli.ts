import { execFile } from "node:child_process";

/// Runs the CLI with an args array (no shell) and optionally pipes UTF-8 input
/// over stdin so snippet content never appears in process arguments or hits ARG_MAX.
export function runGancho(cliPath: string, args: string[], stdin?: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const child = execFile(cliPath, args, (error) => (error ? reject(error) : resolve()));
    if (stdin !== undefined && child.stdin) {
      // If the CLI exits early (e.g., ENOENT, invalid flag, or secret refusal),
      // writing a large buffer can emit EPIPE on stdin; ignore stream errors so
      // execFile's callback reports the actual process error.
      child.stdin.on("error", () => {});
      child.stdin.end(stdin, "utf8");
    }
  });
}
