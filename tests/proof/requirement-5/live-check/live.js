// Task R5-10's check (see live.html), with the live pages' own connectLive. A headless page can't talk to the script
// that opened it, so each result is a request to /health that nginx-checks.sh finds in Nginx's access log
import { connectLive, signIn } from "../js/session.js";

// Only fixed enums/sequence numbers become loggable IDs; no error messages or credentials.
const probeId = (batch, i, result = "") =>
  ({ connect: 7, state: 8, reload: 9 }[batch]).toString(16).padStart(8, "0") +
  i.toString(16).padStart(16, "0") +
  ({ live: 1, reconnecting: 2, offline: 3 }[result] ?? 4).toString(16).padStart(8, "0");
const report = (batch, i, result) =>
  fetch("/health", { headers: { "X-Correlation-ID": probeId(batch, i, result) } }).catch(() => {});

const credentials = new URLSearchParams(location.hash.slice(1));
const token = await signIn(credentials.get("email"), credentials.get("password"));

// Ten page loads: connect as the live pages do, then leave
for (let i = 1; i <= 10; i++) {
  try {
    const connection = await connectLive({
      hub: "/hubs/admin", token, handlers: {}, onState: () => {}, onReconnected: async () => {},
    });
    await report("connect", i, "live");
    await connection.stop();
  } catch {
    await report("connect", i, "failed");
  }
}

// One connection that stays open. The script stops the instance it is on: the page has to reconnect through Nginx and
// reload what it shows, as onReconnected does on the live pages (the admin page reloads its orders)
let change = 0;
await connectLive({
  hub: "/hubs/admin",
  token,
  handlers: {},
  onState: state => report("state", ++change, state),
  onReconnected: () => fetch("/api/v1/orders", { headers: { Authorization: `Bearer ${token}`, "X-Correlation-ID": probeId("reload", 1) } }),
});
