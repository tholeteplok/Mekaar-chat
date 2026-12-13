// delete-account — MEKAAR 2.0 (HA-03, HA-04, Gelombang 5 E1)
//
// Supabase Edge Function untuk penghapusan akun permanen dengan:
// 1. Verifikasi JWT sesi aktif (auth.getUser) ATAU jalur terproteksi khusus
//    akun tersuspensi tanpa sesi aktif (rate-limited + anti-enumerasi).
// 2. Re-autentikasi server via kata sandi (signInWithPassword atau crypt()
//    khusus tersuspensi) ATAU Google ID Token (verifikasi OIDC JWKS ketat).
// 3. Eksekusi delete_account_atomic(p_user_id) via service_role.
// 4. Penghapusan objek avatar pribadi di bucket 'avatars' & batching objek
//    chat-media non-hold dari purge_media_paths (batch 100).

import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const GOOGLE_JWKS_URL = "https://www.googleapis.com/oauth2/v3/certs";
const DEFAULT_GOOGLE_WEB_CLIENT_ID =
  "5478970655-cc7ai5bm7370leogup4pkv32rkrs1lae.apps.googleusercontent.com";
const GOOGLE_TOKEN_MAX_AGE_SECONDS = 300;
const SUSPENDED_RATE_LIMIT_MAX = 5;
const RATE_LIMIT_WINDOW_SECONDS = 60;
const STORAGE_BATCH_SIZE = 100;

interface DeleteAccountPayload {
  password?: string;
  googleIdToken?: string;
  suspendedDeletion?: boolean;
  identifier?: string;
}

interface GoogleJwk extends JsonWebKey {
  kid?: string;
  alg?: string;
  use?: string;
}

interface GoogleIdClaims {
  iss?: string;
  aud?: string | string[];
  sub?: string;
  email?: string;
  email_verified?: boolean | string;
  exp?: number;
  iat?: number;
}

interface UserIdentityLike {
  id?: string;
  provider?: string;
  identity_data?: Record<string, unknown> | null;
}

let jwksCache: { keys: GoogleJwk[]; fetchedAt: number } | null = null;

function jsonResponse(
  body: Record<string, unknown>,
  status: number,
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function getClientIp(req: Request): string {
  const forwardedFor = req.headers.get("x-forwarded-for");
  if (forwardedFor) {
    const hops = forwardedFor
      .split(",")
      .map((s) => s.trim())
      .filter((s) => s.length > 0);
    if (hops.length > 0) {
      return hops[hops.length - 1];
    }
  }
  return "unknown";
}

async function checkPersistentRateLimit(
  adminClient: ReturnType<typeof createClient>,
  bucketType: "ip" | "subj",
  attemptKey: string,
): Promise<boolean> {
  const { data, error } = await adminClient.rpc(
    "check_and_record_suspended_delete_attempt",
    {
      p_bucket_type: bucketType,
      p_attempt_key: attemptKey,
      p_max_attempts: SUSPENDED_RATE_LIMIT_MAX,
      p_window_seconds: RATE_LIMIT_WINDOW_SECONDS,
    },
  );
  if (error) {
    console.error("suspended rate limit RPC error:", error.message);
    return false;
  }
  return data === true;
}

async function applyTimingJitter(): Promise<void> {
  await new Promise((r) => setTimeout(r, 100 + Math.random() * 80));
}

function decodeBase64UrlToBytes(input: string): Uint8Array {
  const padded = input.replace(/-/g, "+").replace(/_/g, "/") +
    "=".repeat((4 - (input.length % 4)) % 4);
  const bin = atob(padded);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i += 1) {
    bytes[i] = bin.charCodeAt(i);
  }
  return bytes;
}

async function fetchGoogleJwks(forceRefresh = false): Promise<GoogleJwk[]> {
  const now = Date.now();
  if (!forceRefresh && jwksCache && (now - jwksCache.fetchedAt) < 300_000) {
    return jwksCache.keys;
  }
  const res = await fetch(GOOGLE_JWKS_URL);
  if (!res.ok) {
    throw new Error(`JWKS fetch failed (${res.status})`);
  }
  const data = await res.json();
  const keys = Array.isArray(data?.keys) ? (data.keys as GoogleJwk[]) : [];
  if (keys.length === 0) {
    throw new Error("JWKS empty");
  }
  jwksCache = { keys, fetchedAt: now };
  return keys;
}

async function verifyGoogleIdTokenStrict(
  idToken: string,
  expectedAud: string,
): Promise<GoogleIdClaims | null> {
  const parts = idToken.split(".");
  if (parts.length !== 3) return null;

  const [headerB64, payloadB64, sigB64] = parts;
  let header: { alg?: string; kid?: string };
  let claims: GoogleIdClaims;
  try {
    header = JSON.parse(new TextDecoder().decode(decodeBase64UrlToBytes(headerB64)));
    claims = JSON.parse(new TextDecoder().decode(decodeBase64UrlToBytes(payloadB64)));
  } catch {
    return null;
  }

  if (header.alg !== "RS256" || typeof header.kid !== "string" || !header.kid) {
    return null;
  }

  let keys: GoogleJwk[];
  try {
    keys = await fetchGoogleJwks(false);
  } catch {
    return null;
  }

  let jwk = keys.find((k) => k.kid === header.kid && k.kty === "RSA");
  if (!jwk) {
    try {
      keys = await fetchGoogleJwks(true);
      jwk = keys.find((k) => k.kid === header.kid && k.kty === "RSA");
    } catch {
      return null;
    }
  }
  if (!jwk) return null;

  try {
    const cryptoKey = await crypto.subtle.importKey(
      "jwk",
      jwk,
      { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
      false,
      ["verify"],
    );
    const signingInput = new TextEncoder().encode(`${headerB64}.${payloadB64}`);
    const signature = decodeBase64UrlToBytes(sigB64);
    const verified = await crypto.subtle.verify(
      "RSASSA-PKCS1-v1_5",
      cryptoKey,
      signature,
      signingInput,
    );
    if (!verified) return null;
  } catch {
    return null;
  }

  const iss = claims.iss ?? "";
  if (iss !== "accounts.google.com" && iss !== "https://accounts.google.com") {
    return null;
  }

  const audMatch = Array.isArray(claims.aud)
    ? claims.aud.includes(expectedAud)
    : claims.aud === expectedAud;
  if (!audMatch) return null;

  const nowSec = Math.floor(Date.now() / 1000);
  if (typeof claims.exp !== "number" || claims.exp <= nowSec) {
    return null;
  }
  if (
    typeof claims.iat !== "number" ||
    (nowSec - claims.iat) > GOOGLE_TOKEN_MAX_AGE_SECONDS ||
    claims.iat > (nowSec + 60)
  ) {
    return null;
  }

  if (typeof claims.sub !== "string" || !claims.sub.trim()) return null;

  const rawEmail = typeof claims.email === "string" ? claims.email.trim() : "";
  if (rawEmail.length > 0) {
    const emailVerified =
      claims.email_verified === true || claims.email_verified === "true";
    if (!emailVerified) return null;
  }

  return claims;
}

function hasMatchingGoogleIdentity(
  identities: unknown,
  expectedSub: string,
): boolean {
  if (!Array.isArray(identities)) return false;
  for (const raw of identities) {
    const item = raw as UserIdentityLike;
    if (item?.provider !== "google") continue;
    const identitySub = typeof item.identity_data?.sub === "string" &&
        item.identity_data.sub.trim().length > 0
      ? item.identity_data.sub.trim()
      : item.id;
    if (identitySub === expectedSub) {
      return true;
    }
  }
  return false;
}

function hasGoogleIdentityWithoutSub(identities: unknown): boolean {
  if (!Array.isArray(identities)) return false;
  return identities.some((raw) => {
    const item = raw as UserIdentityLike;
    if (item?.provider !== "google") return false;
    const rawSub = item.identity_data?.sub;
    return typeof rawSub !== "string" || rawSub.trim().length === 0;
  });
}

function evaluateGoogleClaimsForAccount(params: {
  claims: GoogleIdClaims;
  identities: unknown;
  accountEmail?: string | null;
  allowFallbackWithoutSub?: boolean;
}): boolean {
  const expectedSub = typeof params.claims.sub === "string"
    ? params.claims.sub.trim()
    : "";
  if (!expectedSub) return false;

  const subMatches = hasMatchingGoogleIdentity(params.identities, expectedSub);
  const tokenEmail = typeof params.claims.email === "string"
    ? params.claims.email.trim().toLowerCase()
    : "";
  const accountEmail = typeof params.accountEmail === "string"
    ? params.accountEmail.trim().toLowerCase()
    : "";

  if (tokenEmail.length > 0) {
    const emailVerified = params.claims.email_verified === true ||
      params.claims.email_verified === "true";
    if (!emailVerified) return false;
    if (accountEmail.length > 0 && tokenEmail !== accountEmail) {
      return false;
    }
  }

  if (subMatches) {
    return true;
  }

  if (
    params.allowFallbackWithoutSub === true &&
    hasGoogleIdentityWithoutSub(params.identities) &&
    tokenEmail.length > 0 &&
    accountEmail.length > 0 &&
    tokenEmail === accountEmail
  ) {
    return true;
  }

  return false;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return jsonResponse({ code: "METHOD_NOT_ALLOWED", error: "Method not allowed" }, 405);
  }

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY");
    const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    const googleWebClientId =
      Deno.env.get("GOOGLE_WEB_CLIENT_ID") || DEFAULT_GOOGLE_WEB_CLIENT_ID;

    if (!supabaseUrl || !supabaseAnonKey || !supabaseServiceRoleKey) {
      console.error("delete-account env tidak lengkap");
      return jsonResponse({ code: "INTERNAL_ERROR", error: "Kesalahan internal server" }, 500);
    }

    let payload: DeleteAccountPayload;
    try {
      payload = await req.json();
    } catch {
      return jsonResponse({ code: "INVALID_PAYLOAD", error: "Format permintaan tidak valid" }, 400);
    }

    const password = typeof payload.password === "string" ? payload.password : "";
    const googleIdToken =
      typeof payload.googleIdToken === "string" ? payload.googleIdToken.trim() : "";
    const suspendedDeletion = payload.suspendedDeletion === true;
    const identifier =
      typeof payload.identifier === "string" ? payload.identifier.trim() : "";

    if (!password && !googleIdToken) {
      return jsonResponse(
        {
          code: "VERIFICATION_REQUIRED",
          error: "Verifikasi kata sandi atau akun Google wajib dilakukan untuk menghapus akun.",
        },
        400,
      );
    }

    const adminClient = createClient(supabaseUrl, supabaseServiceRoleKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });

    const authHeader = req.headers.get("Authorization") ?? "";
    const jwt = authHeader.replace(/^Bearer\s+/i, "").trim();

    let targetUserId: string | null = null;

    if (jwt && !suspendedDeletion) {
      const userClient = createClient(supabaseUrl, supabaseAnonKey, {
        auth: { autoRefreshToken: false, persistSession: false },
        global: { headers: { Authorization: `Bearer ${jwt}` } },
      });

      const { data: userData, error: userErr } = await userClient.auth.getUser(jwt);
      if (userErr || !userData?.user) {
        return jsonResponse({ code: "UNAUTHORIZED", error: "Sesi autentikasi tidak valid" }, 401);
      }

      const targetUser = userData.user;

      if (password) {
        if (!targetUser.email || !targetUser.email.trim()) {
          return jsonResponse({ code: "UNAUTHORIZED", error: "Sesi autentikasi tidak valid" }, 401);
        }

        const reauthClient = createClient(supabaseUrl, supabaseAnonKey, {
          auth: { autoRefreshToken: false, persistSession: false },
        });

        const { data: reauthData, error: reauthErr } =
          await reauthClient.auth.signInWithPassword({
            email: targetUser.email,
            password,
          });

        if (reauthErr || !reauthData?.user || reauthData.user.id !== targetUser.id) {
          return jsonResponse(
            {
              code: "INVALID_PASSWORD",
              error: "Kata sandi salah. Verifikasi gagal.",
            },
            403,
          );
        }
        targetUserId = targetUser.id;
      } else if (googleIdToken) {
        const claims = await verifyGoogleIdTokenStrict(googleIdToken, googleWebClientId);
        const googleOk = claims
          ? evaluateGoogleClaimsForAccount({
              claims,
              identities: targetUser.identities,
              accountEmail: targetUser.email,
            })
          : false;

        if (!claims || !googleOk) {
          await applyTimingJitter();
          return jsonResponse(
            {
              code: "VERIFICATION_FAILED",
              error: "Verifikasi identitas Google gagal. Penghapusan akun dibatalkan.",
            },
            403,
          );
        }
        targetUserId = targetUser.id;
      }
    } else {
      if (!suspendedDeletion) {
        return jsonResponse({ code: "UNAUTHORIZED", error: "Sesi autentikasi tidak ditemukan" }, 401);
      }

      const clientIp = getClientIp(req);
      const ipAllowed = await checkPersistentRateLimit(adminClient, "ip", clientIp);
      if (!ipAllowed) {
        return jsonResponse(
          {
            code: "RATE_LIMITED",
            error: "Terlalu banyak percobaan verifikasi. Coba lagi sebentar.",
          },
          429,
        );
      }

      if (password) {
        const rateSubject = identifier.toLowerCase();
        if (!rateSubject) {
          await applyTimingJitter();
          return jsonResponse(
            {
              code: "VERIFICATION_FAILED",
              error: "Verifikasi akun gagal. Periksa kembali identitas dan kata sandi Anda.",
            },
            403,
          );
        }

        const subjAllowed = await checkPersistentRateLimit(
          adminClient,
          "subj",
          `id:${rateSubject}`,
        );
        if (!subjAllowed) {
          return jsonResponse(
            {
              code: "RATE_LIMITED",
              error: "Terlalu banyak percobaan verifikasi. Coba lagi sebentar.",
            },
            429,
          );
        }

        const { data: verifyRes, error: verifyErr } = await adminClient.rpc(
          "verify_suspended_user_password",
          {
            p_identifier: identifier,
            p_password: password,
          },
        );

        const verified =
          !verifyErr &&
          verifyRes &&
          typeof verifyRes === "object" &&
          (verifyRes as Record<string, unknown>).valid === true &&
          typeof (verifyRes as Record<string, unknown>).user_id === "string";

        if (!verified) {
          await applyTimingJitter();
          return jsonResponse(
            {
              code: "VERIFICATION_FAILED",
              error: "Verifikasi akun gagal. Periksa kembali identitas dan kata sandi Anda.",
            },
            403,
          );
        }

        targetUserId = (verifyRes as Record<string, unknown>).user_id as string;
      } else if (googleIdToken) {
        const claims = await verifyGoogleIdTokenStrict(googleIdToken, googleWebClientId);
        const claimSub = typeof claims?.sub === "string" ? claims.sub.trim() : "";
        if (!claims || !claimSub) {
          await applyTimingJitter();
          return jsonResponse(
            {
              code: "VERIFICATION_FAILED",
              error: "Verifikasi identitas Google gagal. Penghapusan akun dibatalkan.",
            },
            403,
          );
        }

        const googleSubAllowed = await checkPersistentRateLimit(
          adminClient,
          "subj",
          `google:${claimSub}`,
        );
        if (!googleSubAllowed) {
          return jsonResponse(
            {
              code: "RATE_LIMITED",
              error: "Terlalu banyak percobaan verifikasi. Coba lagi sebentar.",
            },
            429,
          );
        }

        const { data: subResolved, error: subResolveErr } = await adminClient.rpc(
          "resolve_suspended_user_by_google_sub",
          { p_sub: claimSub },
        );

        let rec = (!subResolveErr && subResolved && typeof subResolved === "object")
          ? (subResolved as Record<string, unknown>)
          : null;
        let usedEmailFallback = false;

        const tokenEmail = typeof claims.email === "string" ? claims.email.trim() : "";
        if ((!rec || rec.found !== true) && tokenEmail.length > 0) {
          const { data: emailResolved, error: emailResolveErr } = await adminClient.rpc(
            "resolve_suspended_user_by_email",
            { p_email: tokenEmail },
          );
          if (!emailResolveErr && emailResolved && typeof emailResolved === "object") {
            rec = emailResolved as Record<string, unknown>;
            usedEmailFallback = true;
          }
        }

        if (
          !rec ||
          rec.found !== true ||
          rec.is_suspended !== true ||
          typeof rec.user_id !== "string"
        ) {
          await applyTimingJitter();
          return jsonResponse(
            {
              code: "VERIFICATION_FAILED",
              error: "Verifikasi identitas Google gagal. Penghapusan akun dibatalkan.",
            },
            403,
          );
        }

        const { data: adminUserData, error: adminUserErr } =
          await adminClient.auth.admin.getUserById(rec.user_id);

        const googleIdentityValid =
          !adminUserErr &&
          adminUserData?.user &&
          evaluateGoogleClaimsForAccount({
            claims,
            identities: adminUserData.user.identities,
            accountEmail: adminUserData.user.email,
            allowFallbackWithoutSub: usedEmailFallback,
          });

        if (!googleIdentityValid) {
          await applyTimingJitter();
          return jsonResponse(
            {
              code: "VERIFICATION_FAILED",
              error: "Verifikasi identitas Google gagal. Penghapusan akun dibatalkan.",
            },
            403,
          );
        }

        targetUserId = rec.user_id;
      }
    }

    if (!targetUserId) {
      return jsonResponse(
        {
          code: "VERIFICATION_FAILED",
          error: "Verifikasi identitas gagal.",
        },
        403,
      );
    }

    const { data: rpcData, error: rpcErr } = await adminClient.rpc(
      "delete_account_atomic",
      { p_user_id: targetUserId },
    );

    if (rpcErr) {
      const msg = (rpcErr.message || "").toUpperCase();
      if (msg.includes("LEGAL_HOLD_BLOCKED")) {
        return jsonResponse(
          {
            code: "LEGAL_HOLD_BLOCKED",
            error: "Akun sedang dalam penahanan bukti hukum. Penghapusan akun diblokir.",
          },
          403,
        );
      }
      if (msg.includes("ACTIVE_SOS_BLOCKED")) {
        return jsonResponse(
          {
            code: "ACTIVE_SOS_BLOCKED",
            error: "Akhiri sesi SOS darurat aktif terlebih dahulu sebelum menghapus akun.",
          },
          409,
        );
      }

      console.error("delete_account_atomic failed:", rpcErr.message);
      return jsonResponse(
        {
          code: "DELETE_FAILED",
          error: "Gagal memproses penghapusan akun di server.",
        },
        500,
      );
    }

    try {
      const { data: listed } = await adminClient.storage
        .from("avatars")
        .list(targetUserId, { limit: 100 });

      if (listed && listed.length > 0) {
        const pathsToRemove = listed
          .map((obj) => obj.name)
          .filter((name) => Boolean(name) && !name.startsWith("group_"))
          .map((name) => `${targetUserId}/${name}`);

        if (pathsToRemove.length > 0) {
          await adminClient.storage.from("avatars").remove(pathsToRemove);
        }
      }
    } catch (storageErr) {
      console.warn("delete-account avatar cleanup warning:", storageErr);
    }

    const rawPurgeMediaPaths = Array.isArray(
      (rpcData as Record<string, unknown> | null)?.purge_media_paths,
    )
      ? ((rpcData as Record<string, unknown>).purge_media_paths as unknown[])
          .filter((p): p is string => typeof p === "string" && p.trim().length > 0)
      : [];

    const normalizedMediaPaths = Array.from(
      new Set(
        rawPurgeMediaPaths
          .map((p) => p.trim())
          .filter((p) => p.length > 0),
      ),
    );

    let safeMediaPaths: string[] = [];
    let skippedLegalHoldCount = 0;
    let removedMediaCount = 0;
    let failedMediaBatches = 0;
    const failedMediaPaths: string[] = [];
    let recheckFailed = false;

    if (normalizedMediaPaths.length > 0) {
      const { data: verifiedPaths, error: filterErr } = await adminClient.rpc(
        "filter_unheld_chat_media_paths",
        { p_paths: normalizedMediaPaths, p_already_decoded: true },
      );

      if (filterErr || !Array.isArray(verifiedPaths)) {
        recheckFailed = true;
        failedMediaBatches += 1;
        failedMediaPaths.push(...normalizedMediaPaths);
        console.error("delete-account filter_unheld_chat_media_paths failed:", {
          requested: normalizedMediaPaths.length,
          error: filterErr?.message ?? "invalid_rpc_payload",
        });
      } else {
        safeMediaPaths = Array.from(
          new Set(
            verifiedPaths
              .filter((p): p is string => typeof p === "string" && p.trim().length > 0)
              .map((p) => p.trim()),
          ),
        );
        const safeSet = new Set(safeMediaPaths);
        skippedLegalHoldCount = normalizedMediaPaths.filter((p) => !safeSet.has(p)).length;
      }

      for (let i = 0; i < safeMediaPaths.length; i += STORAGE_BATCH_SIZE) {
        const batch = safeMediaPaths.slice(i, i + STORAGE_BATCH_SIZE);
        try {
          const { error: mediaRemoveErr } = await adminClient.storage
            .from("chat-media")
            .remove(batch);
          if (mediaRemoveErr) {
            failedMediaBatches += 1;
            failedMediaPaths.push(...batch);
            console.error("delete-account chat-media batch cleanup error:", {
              batchStart: i,
              batchLength: batch.length,
              error: mediaRemoveErr.message,
            });
          } else {
            removedMediaCount += batch.length;
          }
        } catch (mediaErr) {
          failedMediaBatches += 1;
          failedMediaPaths.push(...batch);
          console.error("delete-account chat-media batch cleanup exception:", {
            batchStart: i,
            batchLength: batch.length,
            error: String(mediaErr),
          });
        }
      }
    }

    return jsonResponse(
      {
        deleted: true,
        media_cleanup: {
          status: failedMediaBatches > 0 || recheckFailed ? "partial_failure" : "complete",
          requested: normalizedMediaPaths.length,
          removed: removedMediaCount,
          skipped_legal_hold: skippedLegalHoldCount,
          failed_batches: failedMediaBatches,
          failed_paths: failedMediaPaths,
        },
      },
      200,
    );
  } catch (err) {
    console.error("delete-account unhandled error:", err);
    return jsonResponse(
      { code: "INTERNAL_ERROR", error: "Terjadi kesalahan internal server." },
      500,
    );
  }
});
