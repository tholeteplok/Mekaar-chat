// send-push-notification — MEKAAR 2.0
//
// Supabase Edge Function yang dikirim oleh Database Webhooks (pg_net)
// saat ada INSERT di tabel messages atau calls.
//
// Function ini:
// 1. Menerima webhook payload dari pg_net (INSERT record)
// 2. Melookup FCM token penerima dari tabel profiles
// 3. Mengirim FCM push notification via Firebase Admin SDK
//
// â”€â”€ Setup (wajib sebelum deploy) â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
// 1. Set Firebase service account credentials sebagai secret:
//      supabase secrets set FIREBASE_SERVICE_ACCOUNT='{"type":"service_account",...}'
//
//    Atau gunakan variabel individual:
//      supabase secrets set FIREBASE_PROJECT_ID=<project_id>
//      supabase secrets set FIREBASE_CLIENT_EMAIL=<client_email>
//      supabase secrets set FIREBASE_PRIVATE_KEY=<private_key>
//
// 2. Deploy function:
//      supabase functions deploy send-push-notification
//
// 3. Attach database triggers (via migration 38_push_notification_triggers.sql)
//
// Deploy:
//   supabase functions deploy send-push-notification

import { createClient } from "npm:@supabase/supabase-js@2";
import { initializeApp, cert, type App } from "npm:firebase-admin@^12/app";
import { getMessaging } from "npm:firebase-admin@^12/messaging";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

// Rate limit JWT memakai RPC DB service_role-only `consume_edge_rate_limit`
// (tanpa fallback in-memory per isolate).
const PUSH_RATE_WINDOW_SECONDS = 60;
const MESSAGE_INSERT_MAX_AGE_MS = 120_000;
const CALL_INSERT_MAX_AGE_MS = 120_000;
const CALL_UPDATE_MAX_AGE_MS = 60_000;

async function consumePushRateLimitDb(
  supabaseClient: ReturnType<typeof createClient>,
  userId: string,
  table: string,
): Promise<{ allowed: boolean; error: boolean }> {
  const maxRequests = table === "calls" ? 10 : 30;
  try {
    const { data, error } = await supabaseClient.rpc("consume_edge_rate_limit", {
      p_bucket_key: `push:${table}:${userId}`,
      p_max_requests: maxRequests,
      p_window_seconds: PUSH_RATE_WINDOW_SECONDS,
    });
    if (error || typeof data !== "boolean") {
      console.error("send-push-notification: consume_edge_rate_limit gagal.");
      return { allowed: false, error: true };
    }
    return { allowed: data, error: false };
  } catch {
    console.error("send-push-notification: consume_edge_rate_limit exception.");
    return { allowed: false, error: true };
  }
}

function isTimestampStale(rawTs: string | undefined | null, maxAgeMs: number): boolean {
  if (!rawTs || typeof rawTs !== "string") return true;
  const ms = Date.parse(rawTs);
  if (!Number.isFinite(ms)) return true;
  return Date.now() - ms > maxAgeMs;
}

async function isUserSuspended(
  supabaseClient: ReturnType<typeof createClient>,
  profileId: string,
): Promise<boolean> {
  const { data, error } = await supabaseClient
    .from("profiles")
    .select("is_suspended")
    .eq("id", profileId)
    .maybeSingle();
  if (error || !data) return true; // fail-closed
  return data.is_suspended === true;
}

async function isPairBlocked(
  supabaseClient: ReturnType<typeof createClient>,
  userA: string,
  userB: string,
): Promise<boolean> {
  const { data, error } = await supabaseClient
    .from("user_blocks")
    .select("blocker_id")
    .or(`and(blocker_id.eq.${userA},blocked_id.eq.${userB}),and(blocker_id.eq.${userB},blocked_id.eq.${userA})`)
    .limit(1);
  if (error) return true; // fail-closed
  return Array.isArray(data) && data.length > 0;
}

async function getBlockedCounterparts(
  supabaseClient: ReturnType<typeof createClient>,
  senderId: string,
): Promise<Set<string> | null> {
  const blocked = new Set<string>();
  const { data, error } = await supabaseClient
    .from("user_blocks")
    .select("blocker_id, blocked_id")
    .or(`blocker_id.eq.${senderId},blocked_id.eq.${senderId}`);
  if (error || !Array.isArray(data)) return null;
  for (const row of data) {
    if (row.blocker_id === senderId && row.blocked_id) blocked.add(row.blocked_id);
    if (row.blocked_id === senderId && row.blocker_id) blocked.add(row.blocker_id);
  }
  return blocked;
}

// Firebase app singleton (di-initialize sekali per cold start)
let firebaseApp: App | null = null;

function getFirebaseApp(): App {
  if (firebaseApp) return firebaseApp;

  // Coba parse service account JSON lengkap dulu
  const serviceAccountJson = Deno.env.get("FIREBASE_SERVICE_ACCOUNT");
  if (serviceAccountJson) {
    const serviceAccount = JSON.parse(serviceAccountJson);
    firebaseApp = initializeApp({
      credential: cert(serviceAccount),
    });
    return firebaseApp;
  }

  // Fallback: gunakan variabel individual
  const projectId = Deno.env.get("FIREBASE_PROJECT_ID");
  const clientEmail = Deno.env.get("FIREBASE_CLIENT_EMAIL");
  const privateKey = Deno.env.get("FIREBASE_PRIVATE_KEY");

  if (!projectId || !clientEmail || !privateKey) {
    throw new Error(
      "Firebase credentials belum dikonfigurasi. " +
        "Set FIREBASE_SERVICE_ACCOUNT atau FIREBASE_PROJECT_ID + " +
        "FIREBASE_CLIENT_EMAIL + FIREBASE_PRIVATE_KEY sebagai " +
        "Supabase secret.",
    );
  }

  firebaseApp = initializeApp({
    credential: cert({ projectId, clientEmail, privateKey }),
  });
  return firebaseApp;
}

// â”€â”€ Interface untuk webhook payload dari pg_net â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
interface WebhookPayload {
  type: "INSERT" | "UPDATE" | "DELETE";
  table: string;
  schema: string;
  record: Record<string, unknown> | null;
  old_record: Record<string, unknown> | null;
}

interface MessageRecord {
  id: string;
  room_id: string;
  sender_id: string;
  content?: string | null;
  msg_type: string;
  is_deleted: boolean;
  is_silent_deleted?: boolean;
  is_encrypted?: boolean;
  is_control_event?: boolean;
  created_at: string;
}

interface CallRecord {
  id: string;
  room_id: string;
  caller_id: string;
  receiver_id: string;
  call_type: string;
  status: string;
  created_at: string;
  updated_at?: string;
}

// â”€â”€ Helper: deteksi & bersihkan FCM token yang sudah tidak valid â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
// Token invalid (app di-uninstall / token di-revoke) akan terus gagal terkirim
// selamanya kalau tidak dibersihkan. Saat terdeteksi, kita kosongkan
// profiles.fcm_token supaya kegagalan permanen tidak menutupi kegagalan baru
// yang perlu diperhatikan.

function isInvalidTokenError(e: unknown): boolean {
  const code = (e as { code?: string })?.code;
  return typeof code === "string" &&
    (code === "messaging/registration-token-not-registered" ||
      code === "messaging/invalid-registration-token" ||
      code === "messaging/registration-token-not-found");
}

interface DeviceTokenInfo {
  token: string;
  deviceId?: string;
}

async function getUserDeviceTokens(
  supabaseClient: ReturnType<typeof createClient>,
  profileId: string,
  targetDeviceId?: string | null,
): Promise<DeviceTokenInfo[]> {
  try {
    let query = supabaseClient
      .from("user_devices")
      .select("fcm_token, device_id")
      .eq("profile_id", profileId)
      .eq("is_active", true)
      .not("fcm_token", "is", null);

    if (targetDeviceId) {
      query = query.eq("device_id", targetDeviceId);
    }

    const { data: devices, error } = await query;
    if (!error && devices && devices.length > 0) {
      return devices.map((d: { fcm_token: string; device_id: string }) => ({
        token: d.fcm_token,
        deviceId: d.device_id,
      }));
    }
  } catch (e) {
    console.warn(`Query user_devices error (user ${profileId}):`, String(e));
  }

  // Fallback ke profiles.fcm_token
  if (!targetDeviceId) {
    const { data: profile } = await supabaseClient
      .from("profiles")
      .select("fcm_token")
      .eq("id", profileId)
      .single();

    if (profile?.fcm_token) {
      return [{ token: profile.fcm_token }];
    }
  }

  return [];
}

async function clearFcmToken(
  supabaseClient: ReturnType<typeof createClient>,
  profileId: string,
  deviceId?: string,
): Promise<void> {
  try {
    if (deviceId) {
      await supabaseClient
        .from("user_devices")
        .update({ fcm_token: null })
        .eq("profile_id", profileId)
        .eq("device_id", deviceId);
    } else {
      await supabaseClient
        .from("user_devices")
        .update({ fcm_token: null })
        .eq("profile_id", profileId);
    }
    await supabaseClient
      .from("profiles")
      .update({ fcm_token: null })
      .eq("id", profileId);
    console.warn(`FCM token untuk user ${profileId} (device ${deviceId ?? "all"}) dibersihkan (invalid).`);
  } catch (e) {
    console.warn(`Gagal membersihkan FCM token user ${profileId}:`, String(e));
  }
}

function constantTimeEquals(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let result = 0;
  for (let i = 0; i < a.length; i++) {
    result |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return result === 0;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY")!;

    // â”€â”€ 0. Otorisasi Ganda: Webhook Secret (pg_net) ATAU User JWT Bearer Token (Flutter Client) â”€â”€
    const expectedSecret = Deno.env.get("PUSH_WEBHOOK_SECRET");
    const incomingSecret =
      req.headers.get("x-webhook-secret") ||
      req.headers.get("x-push-webhook-secret");
    const authHeader = req.headers.get("Authorization");

    let isAuthorized = false;
    let authenticatedUserId: string | null = null;

    // 1. Jalur Webhook Database (pg_net)
    if (expectedSecret && incomingSecret && constantTimeEquals(expectedSecret, incomingSecret)) {
      isAuthorized = true;
    }
    // 2. Jalur Fallback Klien Flutter Terotentikasi (JWT Bearer Token)
    else if (authHeader && authHeader.startsWith("Bearer ")) {
      const token = authHeader.replace("Bearer ", "").trim();
      const authClient = createClient(supabaseUrl, supabaseAnonKey);
      const {
        data: { user },
        error,
      } = await authClient.auth.getUser(token);
      if (user && !error) {
        isAuthorized = true;
        authenticatedUserId = user.id;
      }
    }

    if (!isAuthorized) {
      console.warn("â›” Unauthorized push notification invocation: Invalid or missing webhook secret/auth token.");
      return new Response(
        JSON.stringify({ error: "Unauthorized: Missing valid auth token or webhook secret" }),
        {
          status: 401,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        },
      );
    }

    // Edge Function bertindak sebagai backend terpercaya (privileged service).
    // Selalu gunakan service_role key agar dapat mengambil fcm_token penerima
    // dari tabel user_devices dan profiles tanpa terhalang RLS (Row Level Security).
    const supabaseClient = createClient(supabaseUrl, supabaseServiceKey);

    const payload: WebhookPayload = await req.json();

    // Hanya proses INSERT dan UPDATE (khusus tabel calls, sos_sessions, & user_trips)
    const isCallUpdate = payload.type === "UPDATE" && payload.table === "calls" && payload.record;
    const isSosUpdate = payload.type === "UPDATE" && payload.table === "sos_sessions" && payload.record;
    const isTripUpdate = payload.type === "UPDATE" && payload.table === "user_trips" && payload.record;
    if ((payload.type !== "INSERT" && !isCallUpdate && !isSosUpdate && !isTripUpdate) || !payload.record) {
      return new Response(JSON.stringify({ ok: true, skipped: true }), {
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Jika dipanggil via JWT Client Token (bukan webhook secret database),
    // batasi HANYA untuk messages dan calls milik authenticated user (anti-spoofing),
    // terapkan rate limit DB per pengguna, dan TIMPA payload.record dengan baris
    // otoritatif dari DB (S-07 / Wave 1).
    if (authenticatedUserId) {
      if (await isUserSuspended(supabaseClient, authenticatedUserId)) {
        return new Response(
          JSON.stringify({ error: "Forbidden: Account suspended" }),
          {
            status: 403,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          },
        );
      }

      const rl = await consumePushRateLimitDb(
        supabaseClient,
        authenticatedUserId,
        payload.table,
      );
      if (rl.error) {
        return new Response(
          JSON.stringify({ error: "Service unavailable: Rate limit check failed" }),
          {
            status: 503,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          },
        );
      }
      if (!rl.allowed) {
        return new Response(
          JSON.stringify({ error: "Too Many Requests: Push rate limit exceeded" }),
          {
            status: 429,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          },
        );
      }

      if (payload.table === "messages") {
        const msgInput = payload.record as Partial<MessageRecord>;
        if (!msgInput.id || !msgInput.room_id) {
          return new Response(
            JSON.stringify({ error: "Forbidden: Invalid message payload" }),
            {
              status: 403,
              headers: { ...corsHeaders, "Content-Type": "application/json" },
            },
          );
        }

        const [{ data: existingMsg, error: msgErr }, { data: membership, error: memErr }] =
          await Promise.all([
            supabaseClient
              .from("messages")
              .select("id, room_id, sender_id, msg_type, is_deleted, is_silent_deleted, is_encrypted, is_control_event, created_at")
              .eq("id", msgInput.id)
              .eq("room_id", msgInput.room_id)
              .eq("sender_id", authenticatedUserId)
              .eq("is_deleted", false)
              .eq("is_silent_deleted", false)
              .maybeSingle(),
            supabaseClient
              .from("room_participants")
              .select("profile_id")
              .eq("room_id", msgInput.room_id)
              .eq("profile_id", authenticatedUserId)
              .is("deleted_at", null)
              .maybeSingle(),
          ]);

        if (msgErr || memErr || !existingMsg || !membership) {
          return new Response(
            JSON.stringify({ error: "Forbidden: Message record or room membership not verified" }),
            {
              status: 403,
              headers: { ...corsHeaders, "Content-Type": "application/json" },
            },
          );
        }

        // Timpa payload.record dengan baris otoritatif dari DB
        payload.record = existingMsg as Record<string, unknown>;
      } else if (payload.table === "calls") {
        const callInput = payload.record as Partial<CallRecord>;
        if (!callInput.id) {
          return new Response(
            JSON.stringify({ error: "Forbidden: Invalid call payload" }),
            {
              status: 403,
              headers: { ...corsHeaders, "Content-Type": "application/json" },
            },
          );
        }

        const { data: existingCall, error: callErr } = await supabaseClient
          .from("calls")
          .select("id, room_id, caller_id, receiver_id, call_type, status, created_at, updated_at")
          .eq("id", callInput.id)
          .or(`caller_id.eq.${authenticatedUserId},receiver_id.eq.${authenticatedUserId}`)
          .maybeSingle();

        if (callErr || !existingCall) {
          return new Response(
            JSON.stringify({ error: "Forbidden: Call record not verified" }),
            {
              status: 403,
              headers: { ...corsHeaders, "Content-Type": "application/json" },
            },
          );
        }

        if (payload.type === "INSERT" && existingCall.caller_id !== authenticatedUserId) {
          return new Response(
            JSON.stringify({ error: "Forbidden: Caller ID does not match authenticated user" }),
            {
              status: 403,
              headers: { ...corsHeaders, "Content-Type": "application/json" },
            },
          );
        }

        // Timpa payload.record dengan baris otoritatif dari DB
        payload.record = existingCall as Record<string, unknown>;
      } else {
        console.warn(
          `⛔ Percobaan trigger push tidak sah untuk tabel '${payload.table}' oleh user ${authenticatedUserId}`,
        );
        return new Response(
          JSON.stringify({
            error: `Forbidden: Push untuk tabel '${payload.table}' hanya diizinkan via database webhook internal`,
          }),
          {
            status: 403,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          },
        );
      }
    }

    // â”€â”€ Handle Message INSERT â”€â”€
    if (payload.table === "messages") {
      const msg = payload.record as MessageRecord;

      // Skip system messages, deleted/silent-deleted messages, dan event kontrol append-only v2
      if (
        msg.msg_type === "system" ||
        msg.is_deleted ||
        msg.is_silent_deleted === true ||
        msg.is_control_event === true
      ) {
        return new Response(JSON.stringify({ ok: true, skipped: true }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // Tolak replay baris basi (> 120 detik pada INSERT)
      if (payload.type === "INSERT" && isTimestampStale(msg.created_at, MESSAGE_INSERT_MAX_AGE_MS)) {
        return new Response(JSON.stringify({ ok: true, skipped: true, reason: "stale_message" }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // Tolak pengirim tersuspensi
      if (await isUserSuspended(supabaseClient, msg.sender_id)) {
        return new Response(JSON.stringify({ ok: true, skipped: true, reason: "sender_suspended" }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // Lookup penerima: semua peserta aktif room kecuali pengirim (EF-03)
      const [{ data: participants, error: partErr }, blockedIds] = await Promise.all([
        supabaseClient
          .from("room_participants")
          .select("profile_id, is_muted, muted_until")
          .eq("room_id", msg.room_id)
          .neq("profile_id", msg.sender_id)
          .is("deleted_at", null),
        getBlockedCounterparts(supabaseClient, msg.sender_id),
      ]);

      if (blockedIds === null) {
        return new Response(
          JSON.stringify({ ok: false, skipped: true, reason: "block_check_failed" }),
          { status: 503, headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      if (partErr || !participants || participants.length === 0) {
        return new Response(
          JSON.stringify({ ok: true, reason: "no_recipients" }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      // Kirim push ke setiap penerima
      const messaging = getMessaging(getFirebaseApp());
      const results = [];

      for (const p of participants) {
        // Lewati penerima yang memiliki relasi blokir dua arah dengan pengirim
        if (blockedIds.has(p.profile_id)) {
          continue;
        }
        // Skip jika participant mute room ini
        if (p.is_muted) {
          const mutedUntil = p.muted_until;
          if (!mutedUntil || new Date(mutedUntil) > new Date()) {
            continue; // masih dalam periode mute
          }
          // mutedUntil sudah lewat — lanjut kirim (mute expired)
        }

        const deviceTokens = await getUserDeviceTokens(
          supabaseClient,
          p.profile_id,
        );
        if (deviceTokens.length === 0) continue;

        for (const dt of deviceTokens) {
          results.push(
            messaging.send({
              token: dt.token,
              // DATA-ONLY + MINIMASI METADATA SERVER (N-01 Opsi A):
              // Hanya kirim pengenal buram + msgType + isEncrypted; tidak mengirim nama/isi.
              // Android menyelesaikan nama dari peta lokal; iOS menerima alert generik.
              data: {
                type: "message",
                roomId: msg.room_id,
                messageId: msg.id,
                senderId: msg.sender_id,
                msgType: msg.msg_type || "text",
                isEncrypted: msg.is_encrypted ? "true" : "false",
              },
              android: {
                priority: "high",
              },
              apns: {
                payload: {
                  aps: {
                    badge: 1,
                    sound: "default",
                    "content-available": 1,
                    alert: {
                      title: "Mekaar",
                      body: "Pesan baru masuk",
                    },
                  },
                },
              },
            }).catch(async (e: unknown) => {
              console.warn(
                `FCM send failed for token (user ${p.profile_id}, device ${dt.deviceId ?? "unknown"}):`,
                String(e),
              );
              if (isInvalidTokenError(e)) {
                await clearFcmToken(supabaseClient, p.profile_id, dt.deviceId);
              }
              return null;
            }),
          );
        }
      }

      const sentCount = (await Promise.all(results)).filter(Boolean).length;
      return new Response(
        JSON.stringify({ ok: true, sent: sentCount, type: "message" }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    // â”€â”€ Handle Call INSERT / UPDATE â”€â”€
    if (payload.table === "calls") {
      const call = payload.record as CallRecord;

      const isIncoming = call.status === "ringing" || call.status === "calling";
      const isMissed = call.status === "missed";
      const isTerminalOrCancelled =
        isMissed ||
        call.status === "ended" ||
        call.status === "declined" ||
        call.status === "failed";

      if (!isIncoming && !isTerminalOrCancelled) {
        return new Response(JSON.stringify({ ok: true, skipped: true }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // Tolak replay baris panggilan basi (> 120s INSERT, > 60s UPDATE)
      if (payload.type === "INSERT" && isTimestampStale(call.created_at, CALL_INSERT_MAX_AGE_MS)) {
        return new Response(JSON.stringify({ ok: true, skipped: true, reason: "stale_call_insert" }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      if (payload.type === "UPDATE" && isTimestampStale(call.updated_at ?? call.created_at, CALL_UPDATE_MAX_AGE_MS)) {
        return new Response(JSON.stringify({ ok: true, skipped: true, reason: "stale_call_update" }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // Tolak pengirim tersuspensi & relasi blokir dua arah
      const [callerSuspended, pairBlocked, receiverPartRes] = await Promise.all([
        isUserSuspended(supabaseClient, call.caller_id),
        isPairBlocked(supabaseClient, call.caller_id, call.receiver_id),
        supabaseClient
          .from("room_participants")
          .select("is_muted, muted_until")
          .eq("room_id", call.room_id)
          .eq("profile_id", call.receiver_id)
          .is("deleted_at", null)
          .maybeSingle(),
      ]);

      if (callerSuspended || pairBlocked) {
        return new Response(
          JSON.stringify({ ok: true, skipped: true, reason: callerSuspended ? "caller_suspended" : "blocked" }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      // Hormati mute penerima untuk SELURUH status panggilan (incoming, missed, ended, declined, failed)
      const receiverPart = receiverPartRes.data;
      if (receiverPartRes.error || !receiverPart) {
        return new Response(
          JSON.stringify({ ok: true, skipped: true, reason: "receiver_not_active_participant" }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }
      if (receiverPart.is_muted) {
        const mutedUntil = receiverPart.muted_until;
        if (!mutedUntil || new Date(mutedUntil) > new Date()) {
          return new Response(
            JSON.stringify({ ok: true, skipped: true, reason: "room_muted" }),
            { headers: { ...corsHeaders, "Content-Type": "application/json" } },
          );
        }
      }

      // Lookup FCM tokens penerima (semua device milik receiver)
      const receiverTokens = await getUserDeviceTokens(
        supabaseClient,
        call.receiver_id,
      );

      if (receiverTokens.length === 0) {
        return new Response(
          JSON.stringify({ ok: true, reason: "no_fcm_token" }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      const showIosAlert = isIncoming || isMissed;
      const genericCallTitle = "Mekaar";
      const genericCallBody = isMissed
        ? "Panggilan tak terjawab"
        : "Panggilan masuk";

      const apnsAps = showIosAlert
        ? {
            alert: {
              title: genericCallTitle,
              body: genericCallBody,
            },
            sound: "default",
            "content-available": 1,
          }
        : {
            "content-available": 1,
          };

      const messaging = getMessaging(getFirebaseApp());
      const callResults = [];

      for (const dt of receiverTokens) {
        callResults.push(
          messaging.send({
            token: dt.token,
            // Android DATA-ONLY high-priority (tanpa blok top-level `notification:`
            // maupun `android.notification:` agar penekanan native Guest/Vault/muted
            // selalu berjalan di MekaarFirebaseMessagingReceiver).
            data: {
              type: "call",
              status: call.status,
              roomId: call.room_id,
              callId: call.id,
              callerId: call.caller_id,
              callType: call.call_type,
            },
            android: {
              priority: "high",
            },
            apns: {
              payload: {
                aps: apnsAps,
              },
            },
          }).catch(async (e: unknown) => {
            console.warn(
              `FCM call send failed (receiver ${call.receiver_id}, device ${dt.deviceId ?? "unknown"}):`,
              String(e),
            );
            if (isInvalidTokenError(e)) {
              await clearFcmToken(supabaseClient, call.receiver_id, dt.deviceId);
            }
            return null;
          }),
        );
      }

      const sentCount = (await Promise.all(callResults)).filter(Boolean).length;

      return new Response(
        JSON.stringify({ ok: true, sent: sentCount, type: "call", status: call.status }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    // ── Handle SOS Session INSERT & UPDATE (SG-06 & SG-07) ──
    if (payload.table === "sos_sessions") {
      const record = payload.record as Record<string, unknown>;
      const userId = record.user_id as string;
      const status = record.status as string;
      const sessionId = record.id as string;

      const isUpdate = payload.type === "UPDATE";
      const terminalStatuses = ["ended", "resolved", "cancelled", "auto_ended"];
      const prevStatus = payload.old_record?.status as string | undefined;

      const isActiveInsert = !isUpdate && status === "active";
      const isTerminalUpdate =
        isUpdate &&
        terminalStatuses.includes(status) &&
        (prevStatus == null || prevStatus === "active");

      if (!isActiveInsert && !isTerminalUpdate) {
        return new Response(JSON.stringify({ ok: true, skipped: true }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // Cari semua guardian aktif yang belum kedaluwarsa (SG-03)
      const nowIso = new Date().toISOString();
      const { data: guardianRelations } = await supabaseClient
        .from("guardians")
        .select("guardian_id")
        .eq("owner_id", userId)
        .eq("status", "active")
        .or(`expires_at.is.null,expires_at.gt.${nowIso}`);

      if (!guardianRelations || guardianRelations.length === 0) {
        return new Response(
          JSON.stringify({ ok: true, reason: "no_guardians" }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      const messaging = getMessaging(getFirebaseApp());
      const results = [];
      const pushType = isTerminalUpdate ? "sos_ended" : "sos";

      // SG-06: Payload data FCM minimal tanpa PII nama/pesan; resolusi lokal di perangkat guardian.
      const pushData = {
        type: pushType,
        sessionId: sessionId,
        userId: userId,
      };

      const apnsAps = isTerminalUpdate
        ? { "content-available": 1 }
        : { "content-available": 1, sound: "default" };

      for (const rel of guardianRelations) {
        const guardianTokens = await getUserDeviceTokens(
          supabaseClient,
          rel.guardian_id,
        );

        for (const dt of guardianTokens) {
          results.push(
            messaging.send({
              token: dt.token,
              // DATA-ONLY — no 'notification' key agar selalu lewat kode native/Dart
              data: pushData,
              android: {
                priority: "high",
              },
              apns: {
                payload: {
                  aps: apnsAps,
                },
              },
            }).catch(async (e: unknown) => {
              console.warn(`FCM SOS (${pushType}) send failed for guardian ${rel.guardian_id} (device ${dt.deviceId ?? "unknown"}):`, String(e));
              if (isInvalidTokenError(e)) {
                await clearFcmToken(supabaseClient, rel.guardian_id, dt.deviceId);
              }
              return null;
            }),
          );
        }
      }

      const sentCount = (await Promise.all(results)).filter(Boolean).length;
      return new Response(
        JSON.stringify({ ok: true, sent: sentCount, type: pushType }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    // ── Handle UserTrip Escalation UPDATE (SG-01) ──
    if (payload.table === "user_trips" && payload.type === "UPDATE") {
      const record = payload.record as Record<string, unknown>;
      const tripId = record.id as string;
      const userId = record.user_id as string;
      const status = record.status as string;
      const prevStatus = payload.old_record?.status as string | undefined;

      if (prevStatus === status || !tripId || !userId) {
        return new Response(JSON.stringify({ ok: true, skipped: true }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      if (status === "delayedWarned") {
        const ownerTokens = await getUserDeviceTokens(supabaseClient, userId);
        if (ownerTokens.length === 0) {
          return new Response(
            JSON.stringify({ ok: true, reason: "no_owner_tokens" }),
            { headers: { ...corsHeaders, "Content-Type": "application/json" } },
          );
        }
        const messaging = getMessaging(getFirebaseApp());
        const results = await Promise.all(
          ownerTokens.map((dt) =>
            messaging.send({
              token: dt.token,
              data: {
                type: "trip_confirm",
                tripId: tripId,
              },
              android: { priority: "high" },
              apns: { payload: { aps: { "content-available": 1, sound: "default" } } },
            }).catch(async (e: unknown) => {
              console.warn(`FCM trip_confirm failed for ${userId}:`, String(e));
              if (isInvalidTokenError(e)) {
                await clearFcmToken(supabaseClient, userId, dt.deviceId);
              }
              return null;
            }),
          ),
        );
        return new Response(
          JSON.stringify({
            ok: true,
            sent: results.filter(Boolean).length,
            type: "trip_confirm",
          }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      if (status === "delayedAlerted") {
        const { data: tripGuardians } = await supabaseClient
          .from("trip_guardians")
          .select("guardian_id")
          .eq("trip_id", tripId);

        const requestedIds = (tripGuardians ?? [])
          .map((g: { guardian_id: string }) => g.guardian_id)
          .filter(Boolean);
        if (requestedIds.length === 0) {
          return new Response(
            JSON.stringify({ ok: true, reason: "no_trip_guardians" }),
            { headers: { ...corsHeaders, "Content-Type": "application/json" } },
          );
        }

        const nowIso = new Date().toISOString();
        const { data: activeGuardians } = await supabaseClient
          .from("guardians")
          .select("guardian_id")
          .eq("owner_id", userId)
          .eq("status", "active")
          .in("guardian_id", requestedIds)
          .or(`expires_at.is.null,expires_at.gt.${nowIso}`);

        if (!activeGuardians || activeGuardians.length === 0) {
          return new Response(
            JSON.stringify({ ok: true, reason: "no_active_trip_guardians" }),
            { headers: { ...corsHeaders, "Content-Type": "application/json" } },
          );
        }

        const messaging = getMessaging(getFirebaseApp());
        const results = [];
        for (const rel of activeGuardians) {
          const guardianTokens = await getUserDeviceTokens(
            supabaseClient,
            rel.guardian_id,
          );
          for (const dt of guardianTokens) {
            results.push(
              messaging.send({
                token: dt.token,
                data: {
                  type: "trip_delayed",
                  tripId: tripId,
                  userId: userId,
                },
                android: { priority: "high" },
                apns: { payload: { aps: { "content-available": 1, sound: "default" } } },
              }).catch(async (e: unknown) => {
                console.warn(`FCM trip_delayed failed for ${rel.guardian_id}:`, String(e));
                if (isInvalidTokenError(e)) {
                  await clearFcmToken(supabaseClient, rel.guardian_id, dt.deviceId);
                }
                return null;
              }),
            );
          }
        }
        const sentCount = (await Promise.all(results)).filter(Boolean).length;
        return new Response(
          JSON.stringify({ ok: true, sent: sentCount, type: "trip_delayed" }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      return new Response(JSON.stringify({ ok: true, skipped: true }), {
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // â”€â”€ Handle Device Command INSERT (Fase 2: Remote Commands) â”€â”€
    if (payload.table === "device_commands") {
      const cmd = payload.record as Record<string, unknown>;
      const targetProfileId = cmd.target_profile_id as string;
      const targetDeviceId = (cmd.target_device_id as string | null) || null;
      const commandType = cmd.command_type as string;
      const commandId = cmd.id as string;
      const cmdPayload = cmd.payload ? JSON.stringify(cmd.payload) : "{}";

      const targetTokens = await getUserDeviceTokens(
        supabaseClient,
        targetProfileId,
        targetDeviceId,
      );

      if (targetTokens.length === 0) {
        return new Response(
          JSON.stringify({ ok: true, reason: "no_fcm_token" }),
          { headers: { ...corsHeaders, "Content-Type": "application/json" } },
        );
      }

      const messaging = getMessaging(getFirebaseApp());
      const results = [];

      for (const dt of targetTokens) {
        results.push(
          messaging.send({
            token: dt.token,
            // DATA-ONLY message untuk remote command
            data: {
              type: "device_command",
              commandId: commandId,
              commandType: commandType,
              payload: cmdPayload,
            },
            android: {
              priority: "high",
            },
            apns: {
              payload: {
                aps: {
                  "content-available": 1,
                },
              },
            },
          }).catch(async (e: unknown) => {
            console.warn(
              `FCM device_command send failed (user ${targetProfileId}, device ${dt.deviceId ?? "unknown"}):`,
              String(e),
            );
            if (isInvalidTokenError(e)) {
              await clearFcmToken(supabaseClient, targetProfileId, dt.deviceId);
            }
            return null;
          }),
        );
      }

      const sentCount = (await Promise.all(results)).filter(Boolean).length;
      return new Response(
        JSON.stringify({ ok: true, sent: sentCount, type: "device_command" }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    // Tabel lain, skip
    return new Response(JSON.stringify({ ok: true, skipped: true }), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (err) {
    console.error("send-push-notification error:", err);
    return new Response(JSON.stringify({ error: "Internal server error" }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
