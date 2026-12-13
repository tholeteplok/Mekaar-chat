// turn-credentials — MEKAAR 2.0
//
// Supabase Edge Function untuk mencetak kredensial TURN Cloudflare berumur pendek
// (24 jam) bagi pengguna terautentikasi Supabase.
//
// Setup sebelum deploy:
//   supabase secrets set CF_TURN_KEY_ID=<key_id> CF_TURN_API_TOKEN=<api_token>
//   supabase functions deploy turn-credentials
//
// verify_jwt menggunakan default config.toml (true); verifikasi JWT manual
// lewat authClient.auth.getUser(token) di bawah menjadi pertahanan lapis kedua.

import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const CLOUDFLARE_TTL_SECONDS = 86400; // 24 jam (maksimum API: 48 jam)
const UPSTREAM_TIMEOUT_MS = 10_000;

// Sliding-window rate limiter in-memory per isolate: 10 req/menit per user.
const RATE_WINDOW_MS = 60_000;
const RATE_MAX_REQUESTS = 10;
const rateBuckets = new Map<string, number[]>();

function checkRateLimit(userId: string): boolean {
  const now = Date.now();
  if (rateBuckets.size > 500) {
    for (const [key, timestamps] of rateBuckets.entries()) {
      const fresh = timestamps.filter((ts) => now - ts < RATE_WINDOW_MS);
      if (fresh.length === 0) rateBuckets.delete(key);
      else rateBuckets.set(key, fresh);
    }
  }
  const recent = (rateBuckets.get(userId) ?? []).filter(
    (ts) => now - ts < RATE_WINDOW_MS,
  );
  if (recent.length >= RATE_MAX_REQUESTS) {
    rateBuckets.set(userId, recent);
    return false;
  }
  recent.push(now);
  rateBuckets.set(userId, recent);
  return true;
}

function jsonResponse(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  // 1. JWT pengguna wajib ada dan sah — tidak pernah melayani anon.
  const authHeader = req.headers.get("Authorization");
  if (!authHeader || !authHeader.startsWith("Bearer ")) {
    return jsonResponse({ error: "Unauthorized" }, 401);
  }
  const token = authHeader.slice("Bearer ".length).trim();
  if (!token) {
    return jsonResponse({ error: "Unauthorized" }, 401);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY");
  if (!supabaseUrl || !supabaseAnonKey) {
    console.error("turn-credentials: SUPABASE_URL/SUPABASE_ANON_KEY belum diset.");
    return jsonResponse({ error: "Service unavailable" }, 502);
  }

  const authClient = createClient(supabaseUrl, supabaseAnonKey);
  const {
    data: { user },
    error: authError,
  } = await authClient.auth.getUser(token);
  if (!user || authError) {
    console.warn("turn-credentials: JWT tidak sah atau kedaluwarsa.");
    return jsonResponse({ error: "Unauthorized" }, 401);
  }

  // 2. Batas laju per-pengguna.
  if (!checkRateLimit(user.id)) {
    return jsonResponse({ error: "Too many requests" }, 429);
  }

  // 3. Cetak kredensial ke Cloudflare.
  const keyId = Deno.env.get("CF_TURN_KEY_ID");
  const apiToken = Deno.env.get("CF_TURN_API_TOKEN");
  if (!keyId || !apiToken) {
    console.error(
      "turn-credentials: secret CF_TURN_KEY_ID/CF_TURN_API_TOKEN belum diset.",
    );
    return jsonResponse({ error: "Service unavailable" }, 502);
  }

  let upstream: Response;
  try {
    upstream = await fetch(
      `https://rtc.live.cloudflare.com/v1/turn/keys/${encodeURIComponent(keyId)}/credentials/generate`,
      {
        method: "POST",
        headers: {
          "Authorization": `Bearer ${apiToken}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ ttl: CLOUDFLARE_TTL_SECONDS }),
        signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
      },
    );
  } catch {
    // Jangan bocorkan detail hulu (termasuk token) ke klien maupun log.
    console.error("turn-credentials: Cloudflare tidak dapat dijangkau.");
    return jsonResponse({ error: "Upstream unavailable" }, 502);
  }

  if (!upstream.ok) {
    console.error(
      `turn-credentials: Cloudflare menolak pencetakan (status ${upstream.status}).`,
    );
    return jsonResponse({ error: "Upstream unavailable" }, 502);
  }

  let upstreamJson: Record<string, unknown>;
  try {
    upstreamJson = (await upstream.json()) as Record<string, unknown>;
  } catch {
    console.error("turn-credentials: respons JSON Cloudflare tidak valid.");
    return jsonResponse({ error: "Upstream unavailable" }, 502);
  }

  // Respons Cloudflare: { iceServers: { urls: [...], username, credential } }
  const iceServers = upstreamJson["iceServers"] as
    | Record<string, unknown>
    | undefined;
  const urls = iceServers?.["urls"];
  const username = iceServers?.["username"];
  const credential = iceServers?.["credential"];
  if (
    !iceServers ||
    !Array.isArray(urls) ||
    urls.length === 0 ||
    typeof username !== "string" ||
    username.length === 0 ||
    typeof credential !== "string" ||
    credential.length === 0
  ) {
    console.error(
      "turn-credentials: respons Cloudflare tidak berbentuk iceServers.",
    );
    return jsonResponse({ error: "Upstream unavailable" }, 502);
  }

  const expiresAt = Math.floor(Date.now() / 1000) + CLOUDFLARE_TTL_SECONDS;
  return jsonResponse({ iceServers, expiresAt }, 200);
});
