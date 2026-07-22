import Anthropic from "@anthropic-ai/sdk";
import { Agent, fetch, setGlobalDispatcher } from "undici";

const dispatcher = new Agent({
  connect: {
    lookup(_hostname, options, callback) {
      if (options.all) callback(null, [{ address: "127.0.0.1", family: 4 }]);
      else callback(null, "127.0.0.1", 4);
    },
  },
});
setGlobalDispatcher(dispatcher);
const localOnlyFetch = (url, init = {}) => fetch(url, { ...init, dispatcher });

const client = new Anthropic({
  apiKey: "sk-test-redacted",
  baseURL: `http://api.anthropic.com:${process.env.SSEYE_PROXY_PORT}`,
  fetch: localOnlyFetch,
  maxRetries: 0,
  timeout: 10_000,
});

const stream = await client.messages.create(
  {
    model: "claude-sonnet-test",
    max_tokens: 64,
    messages: [{ role: "user", content: "Synthetic SDK compatibility probe." }],
    stream: true,
  },
);
let text = "";
let completed = false;
let inputTokens = null;
let outputTokens = null;
for await (const event of stream) {
  if (event.type === "message_start") inputTokens = event.message.usage.input_tokens;
  if (event.type === "content_block_delta" && event.delta.type === "text_delta") text += event.delta.text;
  if (event.type === "message_delta") outputTokens = event.usage.output_tokens;
  if (event.type === "message_stop") completed = true;
}
const result = {
  text,
  completed,
  usage: { input_tokens: inputTokens, output_tokens: outputTokens },
};
const expected = {
  text: "Sunny",
  completed: true,
  usage: { input_tokens: 12, output_tokens: 9 },
};
if (JSON.stringify(result) !== JSON.stringify(expected)) throw new Error(JSON.stringify(result));
console.log(JSON.stringify(result));
await dispatcher.close();
