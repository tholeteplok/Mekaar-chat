// turn-credentials — MEKAAR 2.0
//
// Supabase Edge Function untuk mencetak kredensial TURN Cloudflare berumur pendek
// (4 jam) bagi pengguna terautentikasi Supabase.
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

const CLOUDFLARE_TTL_SECONDS = 14400; // 4 jam (selaras staleMarginSeconds 1 jam di klien)
const UPSTREAM_TIMEOUT_MS = 10_000;
const RATE_WINDOW_SECONDS = 60;
const RATE_MAX_REQUESTS = 10;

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
  const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !supabaseAnonKey || !supabaseServiceKey) {
    console.error("turn-credentials: env Supabase belum lengkap.");
    return jsonResponse({ error: "Service unavailable" }, 503);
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

  const adminClient = createClient(supabaseUrl, supabaseServiceKey);

  // 2. Tolak akun tersuspensi (fail-closed 403/503).
  const { data: profile, error: profileErr } = await adminClient
    .from("profiles")
    .select("is_suspended")
    .eq("id", user.id)
    .maybeSingle();
  if (profileErr || !profile) {
    console.error("turn-credentials: gagal memverifikasi status profil.");
    return jsonResponse({ error: "Service unavailable" }, 503);
  }
  if (profile.is_suspended === true) {
    return jsonResponse({ error: "Forbidden: account suspended" }, 403);
  }

  // 3. Batas laju DB-backed 10/menit per-pengguna (fail-closed, tanpa in-memory fallback).
  const { data: allowed, error: rlErr } = await adminClient.rpc(
    "consume_edge_rate_limit",
    {
      p_bucket_key: `turn:${user.id}`,
      p_max_requests: RATE_MAX_REQUESTS,
      p_window_seconds: RATE_WINDOW_SECONDS,
    },
  );
  if (rlErr || typeof allowed !== "boolean") {
    console.error("turn-credentials: consume_edge_rate_limit gagal.");
    return jsonResponse({ error: "Service unavailable" }, 503);
  }
  if (!allowed) {
    return jsonResponse({ error: "Too many requests" }, 429);
  }

  // 4. Cetak kredensial ke Cloudflare.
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
