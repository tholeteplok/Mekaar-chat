// check-latest-release — MEKAAR 2.0
//
// Supabase Edge Function untuk memproksi dan melakukan caching 5 menit atas
// endpoint GitHub Releases latest (repos/tholeteplok/Mekaar_chat/releases/latest)
// agar klien tidak cepat terkena HTTP 403 rate limit anonim GitHub (60 req/jam/IP).
//
// Setup sebelum deploy:
//   supabase secrets set GITHUB_RELEASES_TOKEN=<fine_grained_pat_readonly_or_empty>
//   supabase functions deploy check-latest-release
//
// Catatan Keamanan & Invarian U-05:
// - Tetap dilindungi JWT pengguna Supabase + sliding-window rate limit per user.
// - DILARANG keras mengarang status "up-to-date" saat upstream gagal.
// - Saat GitHub mengembalikan HTTP 200, kembalikan body JSON mentah GitHub apa
//   adanya (verbatim) agar verifikasi integritas & anti-rollback di klien tetap utuh.

import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, GET, OPTIONS",
};

const GITHUB_LATEST_RELEASE_URL =
  "https://api.github.com/repos/tholeteplok/Mekaar_chat/releases/latest";
const CACHE_TTL_MS = 5 * 60_000; // 5 menit in-memory cache per isolate
const UPSTREAM_TIMEOUT_MS = 10_000;

// Sliding-window rate limiter in-memory per isolate: 15 req/menit per user.
const RATE_WINDOW_MS = 60_000;
const RATE_MAX_REQUESTS = 15;
const rateBuckets = new Map<string, number[]>();

interface CachedRelease {
  body: string;
  cachedAt: number;
}

let cachedRelease: CachedRelease | null = null;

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

function jsonResponse(
  body: unknown,
  status: number,
  extraHeaders: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json",
      ...extraHeaders,
    },
  });
}

function rawJsonResponse(
  rawBody: string,
  status: number,
  extraHeaders: Record<string, string> = {},
): Response {
  return new Response(rawBody, {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json",
      ...extraHeaders,
    },
  });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST" && req.method !== "GET") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  // 1. JWT pengguna wajib ada dan sah — tidak melayani akses anonim.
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
    console.error(
      "check-latest-release: SUPABASE_URL/SUPABASE_ANON_KEY belum diset.",
    );
    return jsonResponse({ error: "Service unavailable" }, 502);
  }

  const authClient = createClient(supabaseUrl, supabaseAnonKey);
  const {
    data: { user },
    error: authError,
  } = await authClient.auth.getUser(token);
  if (!user || authError) {
    console.warn("check-latest-release: JWT tidak sah atau kedaluwarsa.");
    return jsonResponse({ error: "Unauthorized" }, 401);
  }

  // 2. Batas laju per-pengguna.
  if (!checkRateLimit(user.id)) {
    return jsonResponse({ error: "Too many requests" }, 429);
  }

  // 3. Kembalikan cache 5 menit jika masih segar (body mentah GitHub verbatim).
  const now = Date.now();
  if (cachedRelease && now - cachedRelease.cachedAt < CACHE_TTL_MS) {
    return rawJsonResponse(cachedRelease.body, 200, { "X-Cache": "HIT" });
  }

  // 4. Ambil rilis terbaru dari GitHub API dengan timeout 10 detik.
  const githubToken = Deno.env.get("GITHUB_RELEASES_TOKEN")?.trim();
  const headers: Record<string, string> = {
    "User-Agent": "Mekaar-Chat-Edge-Proxy",
    "Accept": "application/vnd.github.v3+json",
  };
  if (githubToken) {
    headers["Authorization"] = `Bearer ${githubToken}`;
  }

  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), UPSTREAM_TIMEOUT_MS);

  try {
    const upstreamRes = await fetch(GITHUB_LATEST_RELEASE_URL, {
      method: "GET",
      headers,
      signal: controller.signal,
    });
    const upstreamBody = await upstreamRes.text();

    if (upstreamRes.status === 200) {
      // Validasi ringan bahwa respons memang JSON objek sebelum di-cache
      try {
        const parsed = JSON.parse(upstreamBody);
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
          return jsonResponse({ error: "Invalid upstream payload" }, 502);
        }
      } catch {
        return jsonResponse({ error: "Invalid upstream JSON" }, 502);
      }

      cachedRelease = { body: upstreamBody, cachedAt: Date.now() };
      return rawJsonResponse(upstreamBody, 200, { "X-Cache": "MISS" });
    }

    // Invarian U-05: JANGAN pernah memalsukan "up-to-date" pada kegagalan upstream.
    // Teruskan status 404 atau status rate-limit / error GitHub secara jujur.
    const passthroughHeaders: Record<string, string> = {};
    const resetHeader = upstreamRes.headers.get("x-ratelimit-reset");
    const remainingHeader = upstreamRes.headers.get("x-ratelimit-remaining");
    if (resetHeader) passthroughHeaders["X-RateLimit-Reset"] = resetHeader;
    if (remainingHeader) {
      passthroughHeaders["X-RateLimit-Remaining"] = remainingHeader;
    }

    if (upstreamRes.status === 404) {
      return rawJsonResponse(
        upstreamBody || JSON.stringify({ message: "Not Found" }),
        404,
        passthroughHeaders,
      );
    }

    return rawJsonResponse(
      upstreamBody ||
        JSON.stringify({
          error: `Upstream GitHub error (HTTP ${upstreamRes.status})`,
        }),
      upstreamRes.status >= 400 ? upstreamRes.status : 502,
      passthroughHeaders,
    );
  } catch (err) {
    console.error("check-latest-release: Gagal menghubungi GitHub API:", err);
    return jsonResponse({ error: "Upstream GitHub unreachable" }, 502);
  } finally {
    clearTimeout(timeout);
  }
});
