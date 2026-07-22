#!/usr/bin/env node

"use strict";

const fs = require("node:fs");
const http2 = require("node:http2");

const [keyPath, certPath, recordPath, portText] = process.argv.slice(2);
if (!keyPath || !certPath || !recordPath || !portText) {
  process.stderr.write("usage: tls_h2_upstream.js KEY CERT RECORDS PORT\n");
  process.exit(64);
}

const responseChunks = [
  Buffer.from(": synthetic h2 stream\r\n\r\n", "utf8"),
  Buffer.from("event: response.output_text.delta\r\ndata: {\"delta\":\"hello\"}\r\n\r\n", "utf8"),
  Buffer.from("event: response.completed\r\ndata: {\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}\r\n\r\n", "utf8"),
];

const server = http2.createSecureServer({
  key: fs.readFileSync(keyPath),
  cert: fs.readFileSync(certPath),
  allowHTTP1: true,
});

server.on("request", (request, response) => {
  const body = [];
  request.on("data", (chunk) => body.push(Buffer.from(chunk)));
  request.on("end", () => {
    const payload = Buffer.concat(body);
    const socket = request.socket;
    const record = {
      method: request.method,
      path: request.url,
      authority: request.headers[":authority"] || request.headers.host || null,
      http_version: request.httpVersion,
      alpn_protocol: socket.alpnProtocol || null,
      body_base64: payload.toString("base64"),
      authorization: request.headers.authorization || null,
      cookie: request.headers.cookie || null,
    };
    fs.appendFileSync(recordPath, JSON.stringify(record) + "\n", { encoding: "utf8", mode: 0o600 });
    response.writeHead(200, {
      "content-type": "text/event-stream; charset=utf-8",
      "cache-control": "no-cache",
    });
    let index = 0;
    const send = () => {
      if (index === responseChunks.length) {
        response.end();
        return;
      }
      response.write(responseChunks[index++]);
      setTimeout(send, 8);
    };
    send();
  });
});

server.on("sessionError", (error) => {
  process.stderr.write(`session error: ${error.message}\n`);
});

server.listen(Number(portText), "127.0.0.1", () => {
  process.stdout.write(JSON.stringify({ type: "ready", port: Number(portText) }) + "\n");
});

const stop = () => server.close(() => process.exit(0));
process.on("SIGTERM", stop);
process.on("SIGINT", stop);
