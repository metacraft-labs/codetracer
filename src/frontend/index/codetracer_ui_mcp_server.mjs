#!/usr/bin/env node
// CodeTracer Desktop UI-Control Stdio MCP Server (zero external npm deps).
//
// Speaks MCP JSON-RPC 2.0 over stdio (newline-delimited JSON per the official
// MCP stdio specification, with automatic Content-Length framing support if a
// client sends LSP-style headers). Forwards authenticated tool calls to the
// local loopback CodeTracer UI MCP bridge over HTTP (`127.0.0.1`).

import http from 'node:http';
import https from 'node:https';
import process from 'node:process';

const SERVER_INFO = {
  name: 'codetracer-ui',
  version: '0.1.0',
};

const SUPPORTED_PROTOCOL_VERSIONS = [
  '2025-06-18',
  '2025-03-26',
  '2024-11-05',
];
const DEFAULT_PROTOCOL_VERSION = '2024-11-05';

export const TOOLS = [
  {
    name: 'codetracer_get_state',
    description:
      'Inspect the live CodeTracer UI state: active trace metadata, active file path, current execution line, open editor tabs, current local variables, and active tracepoints.',
    inputSchema: {
      type: 'object',
      properties: {},
      additionalProperties: false,
    },
  },
  {
    name: 'codetracer_jump_to_value_origin',
    description:
      'Query CodeTracer Value Origin for a variable headlessly (without yanking the active editor unless reveal=true). Returns the resolved origin chain hops and target location.',
    inputSchema: {
      type: 'object',
      properties: {
        variable: {
          type: 'string',
          description: 'Variable name to trace back to its origin.',
        },
        path: {
          type: 'string',
          description: 'Optional source file path.',
        },
        line: {
          type: 'integer',
          minimum: 1,
          description: 'Optional 1-based source line number.',
        },
        reveal: {
          type: 'boolean',
          description: 'Optional flag to also navigate the visible editor (defaults to false for calm headless execution).',
        },
      },
      required: ['variable'],
      additionalProperties: false,
    },
  },
  {
    name: 'codetracer_add_tracepoint',
    description:
      'Create and evaluate an inline CodeTracer tracepoint at a source file line headlessly (without yanking editor tabs unless reveal=true) and return the evaluated tracepoint rows.',
    inputSchema: {
      type: 'object',
      properties: {
        path: {
          type: 'string',
          description: 'Source file path (relative or absolute).',
        },
        line: {
          type: 'integer',
          minimum: 1,
          description: '1-based source line number where the tracepoint is placed.',
        },
        expression: {
          type: 'string',
          description:
            'Tracepoint expression (e.g. "log(i, remaining_vault)" or "i, note.amount").',
        },
        reveal: {
          type: 'boolean',
          description: 'Optional flag to focus and scroll the visible editor (defaults to false).',
        },
      },
      required: ['path', 'line', 'expression'],
      additionalProperties: false,
    },
  },
  {
    name: 'codetracer_step_to_tracepoint_row',
    description:
      'Inspect or jump CodeTracer replay to a specific tracepoint result row or execution step/event and return the stop location and locals (headless by default unless reveal=true).',
    inputSchema: {
      type: 'object',
      properties: {
        row: {
          type: 'integer',
          minimum: 0,
          description: '0-based tracepoint result row index.',
        },
        step: {
          type: 'integer',
          minimum: 0,
          description: 'Execution step, event id, or tick index.',
        },
        path: {
          type: 'string',
          description: 'Optional source file path to disambiguate tracepoints.',
        },
        line: {
          type: 'integer',
          minimum: 1,
          description: 'Optional 1-based source line number to disambiguate tracepoints.',
        },
        reveal: {
          type: 'boolean',
          description: 'Optional flag to focus and scroll the visible editor (defaults to false).',
        },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'codetracer_show_evidence',
    description:
      'Intentionally navigate the visible CodeTracer editor to a specific finding/evidence location (file, line, and optional tracepoint row or step) with a calm focus highlight.',
    inputSchema: {
      type: 'object',
      properties: {
        path: {
          type: 'string',
          description: 'Source file path to reveal in the editor.',
        },
        line: {
          type: 'integer',
          minimum: 1,
          description: '1-based source line number to reveal and highlight.',
        },
        row: {
          type: 'integer',
          minimum: 0,
          description: 'Optional 0-based tracepoint result row index to jump to.',
        },
        step: {
          type: 'integer',
          minimum: 0,
          description: 'Optional execution step/event index to jump to.',
        },
        title: {
          type: 'string',
          description: 'Optional short finding label.',
        },
        summary: {
          type: 'string',
          description: 'Optional concise explanation of the evidence being revealed.',
        },
      },
      required: ['path', 'line'],
      additionalProperties: false,
    },
  },
  {
    name: 'codetracer_re_record_trace',
    description:
      'Clear stale tracepoints and trigger CodeTracer re-record flow for the active trace, returning the reloaded trace status.',
    inputSchema: {
      type: 'object',
      properties: {
        projectOnly: {
          type: 'boolean',
          description: 'Optional flag to re-record only the current project.',
        },
      },
      additionalProperties: false,
    },
  },
];

const TOOL_NAMES = new Set(TOOLS.map((t) => t.name));

const debugEnabled = process.env.CODETRACER_UI_MCP_DEBUG === '1';
function debugLog(msg) {
  if (debugEnabled) {
    process.stderr.write(`[codetracer-ui-mcp] ${msg}\n`);
  }
}

let useContentLengthFraming = false;

function writeMessage(msg) {
  const json = JSON.stringify(msg);
  if (useContentLengthFraming) {
    const byteLen = Buffer.byteLength(json, 'utf8');
    process.stdout.write(`Content-Length: ${byteLen}\r\n\r\n${json}`);
  } else {
    process.stdout.write(`${json}\n`);
  }
}

function sendResult(id, result) {
  writeMessage({ jsonrpc: '2.0', id, result });
}

function sendError(id, code, message, data) {
  const err = { code, message };
  if (data !== undefined) {
    err.data = data;
  }
  writeMessage({ jsonrpc: '2.0', id, error: err });
}

function postBridgeRpc(tool, args) {
  const bridgeUrl = (process.env.CODETRACER_UI_MCP_URL || '').trim();
  const authToken = (process.env.CODETRACER_UI_MCP_TOKEN || '').trim();
  const sessionId = (process.env.CODETRACER_UI_MCP_SESSION_ID || '').trim();

  if (!bridgeUrl || !authToken) {
    return Promise.resolve({
      ok: false,
      error:
        'CodeTracer UI MCP bridge is not configured (missing CODETRACER_UI_MCP_URL or CODETRACER_UI_MCP_TOKEN).',
    });
  }

  let parsedUrl;
  try {
    const base = bridgeUrl.endsWith('/') ? bridgeUrl.slice(0, -1) : bridgeUrl;
    parsedUrl = new URL(`${base}/rpc`);
  } catch (err) {
    return Promise.resolve({
      ok: false,
      error: `Invalid CODETRACER_UI_MCP_URL: ${String(err && err.message ? err.message : err)}`,
    });
  }

  const transport = parsedUrl.protocol === 'https:' ? https : http;
  const payload = JSON.stringify({
    tool,
    arguments: args && typeof args === 'object' ? args : {},
    sessionId,
  });
  const timeoutMs = tool === 'codetracer_re_record_trace' ? 35000 : 20000;

  return new Promise((resolve) => {
    let settled = false;
    const finish = (outcome) => {
      if (!settled) {
        settled = true;
        resolve(outcome);
      }
    };

    const req = transport.request(
      {
        hostname: parsedUrl.hostname,
        port: parsedUrl.port || (parsedUrl.protocol === 'https:' ? 443 : 80),
        path: `${parsedUrl.pathname}${parsedUrl.search}`,
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Content-Length': Buffer.byteLength(payload, 'utf8'),
          Authorization: `Bearer ${authToken}`,
        },
        timeout: timeoutMs,
      },
      (res) => {
        const chunks = [];
        res.on('data', (chunk) => chunks.push(chunk));
        res.on('end', () => {
          const raw = Buffer.concat(chunks).toString('utf8');
          let parsed = null;
          try {
            parsed = raw.length > 0 ? JSON.parse(raw) : null;
          } catch {
            parsed = null;
          }
          if (res.statusCode && res.statusCode >= 200 && res.statusCode < 300) {
            if (parsed && typeof parsed === 'object') {
              finish(parsed);
            } else {
              finish({ ok: true, result: { raw } });
            }
          } else {
            const errMsg =
              (parsed && typeof parsed.error === 'string' && parsed.error) ||
              `UI bridge HTTP ${res.statusCode || 0}: ${raw || 'empty response'}`;
            finish({ ok: false, statusCode: res.statusCode || 0, error: errMsg });
          }
        });
      }
    );

    req.on('timeout', () => {
      req.destroy(new Error(`UI bridge request timed out after ${timeoutMs}ms`));
    });
    req.on('error', (err) => {
      finish({
        ok: false,
        error: `Failed to reach CodeTracer UI bridge: ${String(err && err.message ? err.message : err)}`,
      });
    });

    req.write(payload);
    req.end();
  });
}

async function handleMessage(msg) {
  if (!msg || typeof msg !== 'object') {
    return;
  }

  const hasId = Object.prototype.hasOwnProperty.call(msg, 'id') && msg.id !== undefined;
  const id = msg.id;
  const method = typeof msg.method === 'string' ? msg.method : '';

  if (!method) {
    // Ignore responses or malformed objects without a method.
    return;
  }

  debugLog(`recv method=${method} hasId=${hasId}`);

  // Notifications have no id and expect no response.
  if (method.startsWith('notifications/') || !hasId) {
    return;
  }

  if (method === 'initialize') {
    const clientVersion =
      msg.params && typeof msg.params.protocolVersion === 'string'
        ? msg.params.protocolVersion
        : '';
    const negotiated = SUPPORTED_PROTOCOL_VERSIONS.includes(clientVersion)
      ? clientVersion
      : DEFAULT_PROTOCOL_VERSION;
    sendResult(id, {
      protocolVersion: negotiated,
      capabilities: {
        tools: {
          listChanged: false,
        },
      },
      serverInfo: SERVER_INFO,
      instructions:
        'Control the live CodeTracer debugger UI: inspect active trace state/locals, jump to value origins, add and evaluate tracepoints, step to tracepoint rows or events, and re-record traces.',
    });
    return;
  }

  if (method === 'ping') {
    sendResult(id, {});
    return;
  }

  if (method === 'tools/list') {
    sendResult(id, { tools: TOOLS });
    return;
  }

  if (method === 'resources/list') {
    sendResult(id, { resources: [] });
    return;
  }

  if (method === 'prompts/list') {
    sendResult(id, { prompts: [] });
    return;
  }

  if (method === 'tools/call') {
    const params = msg.params && typeof msg.params === 'object' ? msg.params : {};
    const toolName = typeof params.name === 'string' ? params.name.trim() : '';
    const toolArgs =
      params.arguments && typeof params.arguments === 'object' ? params.arguments : {};

    if (!toolName || !TOOL_NAMES.has(toolName)) {
      sendError(id, -32602, `Unknown tool: ${toolName || '(empty)'}`);
      return;
    }

    const bridgeResp = await postBridgeRpc(toolName, toolArgs);
    if (bridgeResp && bridgeResp.ok === true) {
      const value =
        Object.prototype.hasOwnProperty.call(bridgeResp, 'result')
          ? bridgeResp.result
          : bridgeResp;
      sendResult(id, {
        content: [
          {
            type: 'text',
            text: JSON.stringify(value, null, 2),
          },
        ],
        isError: false,
      });
    } else {
      const errorPayload = {
        ok: false,
        tool: toolName,
        error:
          (bridgeResp && typeof bridgeResp.error === 'string' && bridgeResp.error) ||
          'Unknown CodeTracer UI bridge error',
      };
      sendResult(id, {
        content: [
          {
            type: 'text',
            text: JSON.stringify(errorPayload, null, 2),
          },
        ],
        isError: true,
      });
    }
    return;
  }

  sendError(id, -32601, `Method not found: ${method}`);
}

let inputBuffer = Buffer.alloc(0);
let pendingChain = Promise.resolve();

function enqueueMessage(rawJson) {
  let parsed;
  try {
    parsed = JSON.parse(rawJson);
  } catch (err) {
    debugLog(`JSON parse error: ${String(err && err.message ? err.message : err)}`);
    sendError(null, -32700, 'Parse error');
    return;
  }
  pendingChain = pendingChain
    .then(() => handleMessage(parsed))
    .catch((err) => {
      debugLog(`unhandled error: ${String(err && err.stack ? err.stack : err)}`);
      if (parsed && parsed.id !== undefined) {
        sendError(parsed.id, -32603, 'Internal error');
      }
    });
}

function drainBuffer() {
  while (inputBuffer.length > 0) {
    // Skip leading CR/LF whitespace between messages.
    let start = 0;
    while (start < inputBuffer.length && (inputBuffer[start] === 0x0d || inputBuffer[start] === 0x0a)) {
      start += 1;
    }
    if (start > 0) {
      inputBuffer = inputBuffer.subarray(start);
      if (inputBuffer.length === 0) break;
    }

    // Detect LSP-style Content-Length framing vs standard MCP newline-delimited JSON.
    const prefix = inputBuffer.subarray(0, Math.min(32, inputBuffer.length)).toString('ascii');
    if (/^Content-Length:/i.test(prefix)) {
      const headerEnd = inputBuffer.indexOf('\r\n\r\n');
      const altHeaderEnd = headerEnd >= 0 ? headerEnd : inputBuffer.indexOf('\n\n');
      const sepLen = headerEnd >= 0 ? 4 : 2;
      if (altHeaderEnd < 0) {
        break;
      }
      const headerText = inputBuffer.subarray(0, altHeaderEnd).toString('ascii');
      const match = /Content-Length:\s*(\d+)/i.exec(headerText);
      if (!match) {
        inputBuffer = inputBuffer.subarray(altHeaderEnd + sepLen);
        continue;
      }
      const contentLen = Number.parseInt(match[1], 10);
      const bodyStart = altHeaderEnd + sepLen;
      if (inputBuffer.length < bodyStart + contentLen) {
        break;
      }
      useContentLengthFraming = true;
      const body = inputBuffer.subarray(bodyStart, bodyStart + contentLen).toString('utf8');
      inputBuffer = inputBuffer.subarray(bodyStart + contentLen);
      enqueueMessage(body);
      continue;
    }

    // Standard MCP stdio transport: newline-delimited JSON-RPC.
    const newlineIdx = inputBuffer.indexOf(0x0a);
    if (newlineIdx < 0) {
      break;
    }
    const line = inputBuffer.subarray(0, newlineIdx).toString('utf8').trim();
    inputBuffer = inputBuffer.subarray(newlineIdx + 1);
    if (line.length > 0) {
      enqueueMessage(line);
    }
  }
}

export function startStdioServer() {
  process.stdin.on('data', (chunk) => {
    const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk, 'utf8');
    inputBuffer = Buffer.concat([inputBuffer, buf]);
    drainBuffer();
  });

  process.stdin.on('end', () => {
    // Handle any trailing NDJSON message without a final newline.
    const tail = inputBuffer.toString('utf8').trim();
    inputBuffer = Buffer.alloc(0);
    if (tail.length > 0) {
      enqueueMessage(tail);
    }
    pendingChain.finally(() => {
      process.exit(0);
    });
  });

  process.stdin.on('error', () => {
    process.exit(0);
  });

  process.stdin.resume();
}

// Run automatically when executed directly as a CLI entrypoint.
const isDirectRun =
  process.argv[1] &&
  import.meta.url.endsWith(encodeURI(process.argv[1].replace(/\\/g, '/')));
if (isDirectRun || process.env.CODETRACER_UI_MCP_AUTOSTART !== '0') {
  startStdioServer();
}
