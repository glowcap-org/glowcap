// A local browser can answer or stop the original DM turn after a reload,
// even when its ordinary conversation history is disabled.
import { proveLocalDirectSession } from "./agent_session_proof.ts";

await proveLocalDirectSession();
