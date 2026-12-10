// A stand-in for the `rex` CLI (test/chat_test.lua): `split`/`run` start the command after `--`
// detached in `-c DIR` with the `--env` values and print a creation result; every call is logged
// as a JSON line to $FAKE_REX_LOG. FAKE_REX_FAIL=1 makes it fail like a bad command line.
import { spawn } from "node:child_process";
import * as fs from "node:fs";

const args = process.argv.slice(2);
const log = (x: unknown) => process.env.FAKE_REX_LOG && fs.appendFileSync(process.env.FAKE_REX_LOG, JSON.stringify(x) + "\n");
if (process.env.FAKE_REX_FAIL) {
  console.error("rex: no server");
  process.exit(2);
}
const sub = args[0];
if (sub === "split" || sub === "run") {
  const dash = args.indexOf("--");
  const opts = args.slice(1, dash);
  const cmd = args.slice(dash + 1);
  const cwd = opts[opts.indexOf("-c") + 1];
  const env: Record<string, string> = { ...process.env } as any;
  opts.forEach((o, i) => {
    if (o === "--env") {
      const [k, ...v] = opts[i + 1].split("=");
      env[k] = v.join("=");
    }
  });
  const child = spawn(cmd[0], cmd.slice(1), { cwd, env, detached: true, stdio: "ignore" });
  child.unref();
  log({ sub, opts, cmd, pid: child.pid });
  console.log(JSON.stringify({ block_ids: ["block:fake-agent"] }));
} else {
  log({ sub, args: args.slice(1) });
}
process.exit(0);
