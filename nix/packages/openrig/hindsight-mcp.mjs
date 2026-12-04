import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";

const seatId = process.env.OPENRIG_NODE_ID;
if (!seatId || !/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(seatId)) {
  console.error("Hindsight requires a valid OPENRIG_NODE_ID from an OpenRig seat.");
  process.exit(1);
}

const info = { name: "openrig-hindsight", version: "1.0.0" };
const transport = new StreamableHTTPClientTransport(new URL(`${seatId}/`, process.argv[2]));
const hindsight = new Client(info);

try {
  await hindsight.connect(transport);
  const server = new Server(info, { capabilities: { tools: {} } });
  server.setRequestHandler(ListToolsRequestSchema, ({ params }, { signal }) =>
    hindsight.listTools(params, { signal }),
  );
  server.setRequestHandler(CallToolRequestSchema, ({ params }, { signal }) =>
    hindsight.callTool(params, undefined, { signal }),
  );
  await server.connect(new StdioServerTransport());
  process.stdin.once("end", async () => {
    try {
      await transport.terminateSession();
    } catch (error) {
      console.error("Could not close the Hindsight MCP session:", error.message);
    } finally {
      await hindsight.close();
    }
  });
} catch (error) {
  console.error("Could not start the Hindsight MCP server:", error.message);
  await hindsight.close();
  process.exitCode = 1;
}
