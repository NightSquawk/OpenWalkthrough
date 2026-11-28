import { loopback } from "./library.js";
if (loopback(location.hostname)) {
  let connection,
    current = 0;
  async function start() {
    const version = ++current;
    try {
      const response = await fetch("/desktop/session", { cache: "no-store" });
      if (
        response.ok &&
        (await response.json()).desktop === true &&
        version === current
      )
        connection = new EventSource("/desktop/lifetime");
    } catch {
      /* A standalone server has no desktop session. */
    }
  }
  start();
  addEventListener("pagehide", () => {
    ++current;
    connection?.close();
  });
  addEventListener("pageshow", (event) => {
    if (event.persisted) start();
  });
}
