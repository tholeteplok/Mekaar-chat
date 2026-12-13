// request-password-reset — MEKAAR 2.0 (PM-01 / PM-02)
//
// Supabase Edge Function untuk mengirim tautan/OTP pemulihan kata sandi serta
// memverifikasi OTP + memperbarui kata sandi di server tanpa membocorkan
// keberadaan akun, alamat email, atau token pemulihan ke klien.
//
// Deploy:
//   npx supabase functions deploy request-password-reset

import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

interface ResetRequestPayload {
  action?: "request" | "verify";
  identifier?: string;
  token?: string;
  newPassword?: string;
}

const RESET_RATE_LIMIT_MAX = 5;
const VERIFY_RATE_LIMIT_MAX = 10;
const RATE_LIMIT_WINDOW_MS = 60_000;
const rateAttempts = new Map<string, { count: number; resetAt: number }>();

function escapeIlikePattern(raw: string): string {
  return raw.replace(/[\\%_]/g, (ch) => `\\${ch}`);
}

function getClientIp(req: Request): string {
  const forwardedFor = req.headers.get("x-forwarded-for");
  if (forwardedFor) {
    const first = forwardedFor.split(",")[0]?.trim();
    if (first) return first;
  }
  return req.headers.get("cf-connecting-ip")?.trim() || "unknown";
}

function checkRateLimit(key: string, maxAttempts: number): boolean {
  const now = Date.now();
  const entry = rateAttempts.get(key);
  if (!entry || now >= entry.resetAt) {
    rateAttempts.set(key, { count: 1, resetAt: now + RATE_LIMIT_WINDOW_MS });
    return true;
  }
  if (entry.count >= maxAttempts) {
    return false;
  }
  entry.count += 1;
  return true;
}

async function applyTimingJitter(): Promise<void> {
  await new Promise((r) => setTimeout(r, 100 + Math.random() * 80));
}

function jsonResponse(
  body: Record<string, unknown>,
  status: number,
  extraHeaders: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json", ...extraHeaders },
  });
}

async function resolveTargetEmail(
  adminClient: ReturnType<typeof createClient>,
  identifier: string,
): Promise<string | null> {
  if (identifier.includes("@")) {
    return identifier;
  }
  const { data: profile } = await adminClient
    .from("profiles")
    .select("email")
    .ilike("username", escapeIlikePattern(identifier))
    .maybeSingle();
  if (profile?.email && typeof profile.email === "string") {
    return profile.email;
  }
  return null;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY");

    if (!supabaseUrl || !supabaseServiceRoleKey || !supabaseAnonKey) {
      console.error("request-password-reset env tidak lengkap");
      return jsonResponse({ error: "Kesalahan internal server" }, 500);
    }

    let payload: ResetRequestPayload;
    try {
      payload = await req.json();
    } catch {
      return jsonResponse({ error: "Format request tidak valid" }, 400);
    }

    const action = payload.action === "verify" ? "verify" : "request";
    const identifier = (payload.identifier || "").trim();
    if (!identifier) {
      return jsonResponse({ error: "Email atau username wajib diisi" }, 400);
    }

    const clientIp = getClientIp(req);
    const adminClient = createClient(supabaseUrl, supabaseServiceRoleKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });

    if (action === "verify") {
      const verifyRateKey = `verify:${identifier.toLowerCase()}:${clientIp}`;
      if (!checkRateLimit(verifyRateKey, VERIFY_RATE_LIMIT_MAX)) {
        return new Response(
          JSON.stringify({
            error: "Terlalu banyak percobaan OTP. Coba lagi sebentar.",
          }),
          {
            status: 429,
            headers: {
              ...corsHeaders,
              "Content-Type": "application/json",
              "Retry-After": "60",
            },
          },
        );
      }

      const token = (payload.token || "").trim();
      const newPassword = (payload.newPassword || "").trim();
      if (!/^\d{6}$/.test(token)) {
        return jsonResponse({ error: "Kode OTP harus 6 digit." }, 400);
      }
      if (newPassword.length < 6) {
        return jsonResponse({ error: "Password minimal 6 karakter." }, 400);
      }

      const genericVerifyFailure = async () => {
        await applyTimingJitter();
        return jsonResponse(
          { error: "Kode OTP tidak valid atau sudah kedaluwarsa." },
          401,
        );
      };

      const resolvedEmail = await resolveTargetEmail(adminClient, identifier);
      if (!resolvedEmail) {
        return await genericVerifyFailure();
      }

      const verifyClient = createClient(supabaseUrl, supabaseAnonKey, {
        auth: { autoRefreshToken: false, persistSession: false },
      });

      const { data: verifyData, error: verifyErr } =
        await verifyClient.auth.verifyOtp({
          email: resolvedEmail,
          token,
          type: "recovery",
        });

      if (verifyErr || !verifyData?.user) {
        return await genericVerifyFailure();
      }

      try {
        const { error: updateErr } =
          await adminClient.auth.admin.updateUserById(verifyData.user.id, {
            password: newPassword,
          });
        if (updateErr) {
          console.error("updateUserById recovery failed:", updateErr.message);
          return jsonResponse(
            { error: "Gagal memperbarui kata sandi. Silakan coba lagi." },
            500,
          );
        }

        const eventMarker = `PASSWORD_CHANGED:${crypto.randomUUID()}`;
        try {
          await adminClient
            .from("profiles")
            .update({ last_security_event: eventMarker })
            .eq("id", verifyData.user.id);
        } catch {
          // Non-fatal jika kolom belum bermigrasi di lingkungan dev lama
        }

        const recoveryToken = verifyData.session?.access_token;
        if (recoveryToken) {
          try {
            await adminClient.auth.admin.signOut(recoveryToken, "global");
          } catch {
            // Non-fatal; tetap lanjut tutup sesi klien lokal di bawah
          }
        }
      } finally {
        try {
          await verifyClient.auth.signOut();
        } catch {
          // Abaikan kegagalan cleanup sesi lokal EF
        }
      }

      return jsonResponse(
        { ok: true, message: "Password berhasil diperbarui." },
        200,
      );
    }

    // Mode default: action === "request"
    const requestRateKey = `request:${identifier.toLowerCase()}:${clientIp}`;
    if (!checkRateLimit(requestRateKey, RESET_RATE_LIMIT_MAX)) {
      return new Response(
        JSON.stringify({
          error: "Terlalu banyak permintaan reset. Coba lagi sebentar.",
        }),
        {
          status: 429,
          headers: {
            ...corsHeaders,
            "Content-Type": "application/json",
            "Retry-After": "60",
          },
        },
      );
    }

    const authClient = createClient(supabaseUrl, supabaseAnonKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });

    const targetEmail = await resolveTargetEmail(adminClient, identifier);
    if (targetEmail) {
      const { error: resetErr } = await authClient.auth.resetPasswordForEmail(
        targetEmail,
        { redirectTo: "mekaarchat://reset-password" },
      );
      if (resetErr) {
        console.warn("resetPasswordForEmail server warning:", resetErr.message);
      }
    } else {
      await applyTimingJitter();
    }

    // Respons selalu generik agar keberadaan akun/email tidak pernah bocor (PM-01)
    return jsonResponse(
      {
        ok: true,
        message:
          "Jika akun terdaftar, link/kode pemulihan telah dikirim ke email Anda.",
      },
      200,
    );
  } catch (err) {
    console.error("request-password-reset error:", err);
    return jsonResponse({ error: "Terjadi kesalahan internal server" }, 500);
  }
});
