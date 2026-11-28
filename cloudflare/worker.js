import { libraryRequest } from "./library.js";
import { mcpRequest } from "./mcp.js";

const encoder = new TextEncoder();

function validToken(token) {
  return typeof token === "string" && token.length >= 24 && !/\s/.test(token);
}

async function matchesToken(candidate, secret) {
  const [given, expected] = await Promise.all([candidate, secret].map(
    token => crypto.subtle.digest("SHA-256", encoder.encode(token))
  ));
  return crypto.subtle.timingSafeEqual(given, expected);
}

function privateResponse(response) {
  const secured = new Response(response.body, response);
  secured.headers.set("Cache-Control", "private, no-store");
  secured.headers.set("X-Content-Type-Options", "nosniff");
  secured.headers.set("Referrer-Policy", "no-referrer");
  return secured;
}

async function handlePrivate(request, url, env) {
  const origin = request.headers.get("Origin");
  if (origin && origin !== url.origin) {
    return Response.json({error: "origin not allowed"}, {status: 403});
  }
  if (url.protocol !== "https:" && !["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)) {
    return Response.json({error: "HTTPS required"}, {status: 403});
  }

  const writer = env.WALKTHROUGH_TOKEN;
  const reader = env.WALKTHROUGH_READ_TOKEN;
  if (!validToken(writer) || (reader !== undefined && (!validToken(reader) || writer === reader))) {
    return Response.json({error: "library credentials are not configured"}, {status: 503});
  }
  const candidate = /^Bearer (\S+)$/i.exec(request.headers.get("Authorization") || "")?.[1];
  const readable = url.pathname === "/mcp" || request.method === "GET" || request.method === "HEAD";
  if (!candidate || !(await matchesToken(candidate, writer) ||
      (readable && reader && await matchesToken(candidate, reader)))) {
    return Response.json({error: "library bearer token required"}, {
      status: 401, headers: {"WWW-Authenticate": 'Bearer realm="OpenWalkthrough"'}
    });
  }
  if (url.pathname === "/mcp") return mcpRequest(request, env);
  if (url.pathname.startsWith("/api/")) return libraryRequest(request, env);
  return Response.json({error: "route not found"}, {status: 404});
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (!/^\/(?:api|mcp)(?:\/|$)/.test(url.pathname)) return env.ASSETS.fetch(request);
    try {
      return privateResponse(await handlePrivate(request, url, env));
    } catch {
      return privateResponse(Response.json({error: "library unavailable"}, {status: 500}));
    }
  }
};
