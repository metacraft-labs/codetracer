/**
 * nim-agent-harbor's real-server launcher (`testing/real_server_cli`), for the
 * desktop app's Agent Harbor suites: a real `ah server start` with its own
 * state directory, loopback port and key, driven over the launcher's line
 * protocol (`URL`, `KEY`, `SESSION`, `ERROR`). The launcher is named by
 * `AGENT_HARBOR_REAL_SERVER_CLI` (built by
 * `scripts/test-agent-harbor-sessions-gui.sh`); without it a suite fails,
 * never skips.
 */
import * as childProcess from "node:child_process";
import * as readline from "node:readline";

export type RealServer = {
  url: string;
  key: string;
  create(prompt: string): Promise<string>;
  stop(): Promise<void>;
};

/** Starts the launcher and waits for its address and key. */
export async function startRealServer(apiKey: string): Promise<RealServer> {
  const cli = process.env.AGENT_HARBOR_REAL_SERVER_CLI ?? "";
  if (cli.length === 0) {
    throw new Error(
      "AGENT_HARBOR_REAL_SERVER_CLI is unset: build nim-agent-harbor's " +
        "testing/real_server_cli (scripts/test-agent-harbor-sessions-gui.sh)",
    );
  }
  const child = childProcess.spawn(cli, ["--api-key", apiKey], {
    stdio: ["pipe", "pipe", "inherit"],
  });
  const lines = readline.createInterface({ input: child.stdout! });
  // Only the protocol's lines; the server's own log shares the stream.
  // Each request takes the launcher's next protocol line; an ERROR line
  // fails the request it answers. A line that arrives before its request is
  // asked for (the KEY line comes with the URL line, before the caller
  // awaits it) is kept until it is: dropping it would leave that request,
  // and every one after it, waiting forever.
  const ProtocolWords = ["URL ", "KEY ", "SESSION ", "ERROR "];
  const arrived: string[] = [];
  const waiting: Array<{
    word: string;
    resolve: (rest: string) => void;
    reject: (error: Error) => void;
  }> = [];
  const answer = (
    line: string,
    request: { word: string; resolve: (rest: string) => void; reject: (error: Error) => void },
  ) => {
    if (line.startsWith(request.word)) request.resolve(line.slice(request.word.length));
    else request.reject(new Error(`real-server launcher: ${line}`));
  };
  lines.on("line", (line) => {
    if (!ProtocolWords.some((word) => line.startsWith(word))) return;
    const next = waiting.shift();
    if (next) answer(line, next);
    else arrived.push(line);
  });
  const expectLine = (word: string) =>
    new Promise<string>((resolve, reject) => {
      const request = { word, resolve, reject };
      const line = arrived.shift();
      if (line !== undefined) answer(line, request);
      else waiting.push(request);
    });
  const exited = new Promise<void>((resolve) => child.once("exit", () => resolve()));
  const url = await Promise.race([
    expectLine("URL "),
    exited.then(() => {
      throw new Error("the real-server launcher exited before naming its server");
    }),
  ]);
  const key = await expectLine("KEY ");
  return {
    url,
    key,
    async create(prompt: string) {
      const id = expectLine("SESSION ");
      child.stdin!.write(`create ${prompt}\n`);
      return await id;
    },
    async stop() {
      child.stdin!.end();
      await exited;
    },
  };
}
