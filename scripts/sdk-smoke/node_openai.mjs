import OpenAI from "openai";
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

const client = new OpenAI({
  apiKey: "sk-test-redacted",
  baseURL: `http://api.openai.com:${process.env.SSEYE_PROXY_PORT}/v1`,
  fetch: localOnlyFetch,
  maxRetries: 0,
  timeout: 10_000,
});

const stream = await client.responses.create(
  {
    model: "gpt-5-mini-test",
    input: "Synthetic SDK compatibility probe.",
    stream: true,
  },
);
let text = "";
let completed = false;
let usage = null;
for await (const event of stream) {
  if (event.type === "response.output_text.delta") text += event.delta;
  if (event.type === "response.completed") {
    completed = true;
    usage = {
      input_tokens: event.response.usage?.input_tokens,
      output_tokens: event.response.usage?.output_tokens,
      total_tokens: event.response.usage?.total_tokens,
    };
  }
}
const result = { text, completed, usage };
const expected = {
  text: "Checking weather.",
  completed: true,
  usage: { input_tokens: 20, output_tokens: 7, total_tokens: 27 },
};
if (JSON.stringify(result) !== JSON.stringify(expected)) throw new Error(JSON.stringify(result));
console.log(JSON.stringify(result));
await dispatcher.close();
