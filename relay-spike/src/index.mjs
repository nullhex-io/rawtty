/**
 * Stateless, content-blind E2E push relay for rawtty Milestone 0 (Spike B).
 *
 * Security invariants:
 * - Zero database/KV storage: push tokens live only inside AEAD-sealed handles.
 * - Zero plaintext/payload/token logging.
 * - Hard 2 KiB request cap + Cloudflare Workers Rate Limiting binding.
 * - Production APNs endpoint (TestFlight uses api.push.apple.com, never sandbox)
 *   with mutable-content: 1 and generic fallback alert for the pure-Swift NSE.
 * - Data-only HIGH-priority FCM HTTP v1 payload (no `notification` block) so
 *   Android `RawttyMessagingService.onMessageReceived` runs while locked/backgrounded/swiped away.
 */

const MAX_BODY_BYTES = 2048;
// 1B version + 32B eph pubkey + 24B nonce + 1024B max plaintext + 16B tag = 1097B -> 1463 base64url chars.
const MAX_CIPHERTEXT_CHARS = 1463;
const HANDLE_AAD = new TextEncoder().encode("rawtty-handle-v1");
const APNS_PROD_HOST = "https://api.push.apple.com";
const GOOGLE_TOKEN_URL = "https://oauth2.googleapis.com/token";

let cachedApnsJwt = { token: "", expiresAtMs: 0 };
let cachedFcmAccess = { token: "", projectId: "", expiresAtMs: 0 };

export function resetCachesForTest() {
  cachedApnsJwt = { token: "", expiresAtMs: 0 };
  cachedFcmAccess = { token: "", projectId: "", expiresAtMs: 0 };
}

export function base64UrlEncode(bytes) {
  let binary = "";
  const arr = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  for (let i = 0; i < arr.length; i++) {
    binary += String.fromCharCode(arr[i]);
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function base64UrlDecode(str) {
  let s = str.trim().replace(/-/g, "+").replace(/_/g, "/");
  const rem = s.length % 4;
  if (rem === 2) s += "==";
  else if (rem === 3) s += "=";
  else if (rem === 1) throw new Error("invalid base64url");
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

function pemToDerBytes(pem) {
  const b64 = pem
    .replace(/-----BEGIN [A-Z0-9 ]+-----/g, "")
    .replace(/-----END [A-Z0-9 ]+-----/g, "")
    .replace(/\s+/g, "");
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

async function constantTimeEqual(a, b) {
  const enc = new TextEncoder();
  const ha = new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(a)));
  const hb = new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(b)));
  let diff = 0;
  for (let i = 0; i < ha.length; i++) {
    diff |= ha[i] ^ hb[i];
  }
  return diff === 0;
}

async function importSealKey(keyB64) {
  if (!keyB64) throw new Error("missing HANDLE_SEAL_KEY_B64");
  const raw = base64UrlDecode(keyB64);
  if (raw.length !== 32) throw new Error("HANDLE_SEAL_KEY_B64 must be 32 bytes");
  return crypto.subtle.importKey("raw", raw, { name: "AES-GCM" }, false, [
    "encrypt",
    "decrypt",
  ]);
}

export async function sealHandle(keyB64, { platform, push_token, device_id }) {
  const key = await importSealKey(keyB64);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const plain = new TextEncoder().encode(
    JSON.stringify({ v: 1, p: platform, t: push_token, d: device_id }),
  );
  const ct = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: "AES-GCM", iv, additionalData: HANDLE_AAD },
      key,
      plain,
    ),
  );
  const combined = new Uint8Array(iv.length + ct.length);
  combined.set(iv, 0);
  combined.set(ct, iv.length);
  return base64UrlEncode(combined);
}

export async function unsealHandle(keyB64, handleB64) {
  const key = await importSealKey(keyB64);
  const combined = base64UrlDecode(handleB64);
  if (combined.length <= 12 + 16) throw new Error("invalid handle length");
  const iv = combined.subarray(0, 12);
  const ct = combined.subarray(12);
  const plainBuf = await crypto.subtle.decrypt(
    { name: "AES-GCM", iv, additionalData: HANDLE_AAD },
    key,
    ct,
  );
  const obj = JSON.parse(new TextDecoder().decode(plainBuf));
  if (
    obj.v !== 1 ||
    (obj.p !== "ios" && obj.p !== "android") ||
    typeof obj.t !== "string" ||
    !obj.t ||
    typeof obj.d !== "string" ||
    !obj.d
  ) {
    throw new Error("invalid handle payload");
  }
  return { platform: obj.p, push_token: obj.t, device_id: obj.d };
}

async function getApnsJwt(env) {
  const nowMs = Date.now();
  if (cachedApnsJwt.token && nowMs < cachedApnsJwt.expiresAtMs) {
    return cachedApnsJwt.token;
  }
  if (!env.APNS_KEY_P8 || !env.APNS_KEY_ID || !env.APNS_TEAM_ID) {
    throw new Error("APNs credentials not configured");
  }
  const keyData = pemToDerBytes(env.APNS_KEY_P8);
  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    keyData,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const header = base64UrlEncode(
    new TextEncoder().encode(
      JSON.stringify({ alg: "ES256", kid: env.APNS_KEY_ID }),
    ),
  );
  const iat = Math.floor(nowMs / 1000);
  const claims = base64UrlEncode(
    new TextEncoder().encode(JSON.stringify({ iss: env.APNS_TEAM_ID, iat })),
  );
  const signingInput = `${header}.${claims}`;
  const sig = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      cryptoKey,
      new TextEncoder().encode(signingInput),
    ),
  );
  const jwt = `${signingInput}.${base64UrlEncode(sig)}`;
  cachedApnsJwt = {
    token: jwt,
    // Apple rejects tokens older than 60 min; refresh at 45 min.
    expiresAtMs: nowMs + 45 * 60 * 1000,
  };
  return jwt;
}

async function getFcmAccessToken(env, fetchFn) {
  const nowMs = Date.now();
  if (cachedFcmAccess.token && nowMs < cachedFcmAccess.expiresAtMs) {
    return cachedFcmAccess;
  }
  if (!env.FCM_SERVICE_ACCOUNT_JSON) {
    throw new Error("FCM service account not configured");
  }
  const sa = JSON.parse(env.FCM_SERVICE_ACCOUNT_JSON);
  if (!sa.client_email || !sa.private_key || !sa.project_id) {
    throw new Error("invalid FCM service account JSON");
  }
  const keyData = pemToDerBytes(sa.private_key);
  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    keyData,
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const iat = Math.floor(nowMs / 1000);
  const exp = iat + 3600;
  const header = base64UrlEncode(
    new TextEncoder().encode(JSON.stringify({ alg: "RS256", typ: "JWT" })),
  );
  const claims = base64UrlEncode(
    new TextEncoder().encode(
      JSON.stringify({
        iss: sa.client_email,
        scope: "https://www.googleapis.com/auth/firebase.messaging",
        aud: GOOGLE_TOKEN_URL,
        iat,
        exp,
      }),
    ),
  );
  const signingInput = `${header}.${claims}`;
  const sig = new Uint8Array(
    await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      cryptoKey,
      new TextEncoder().encode(signingInput),
    ),
  );
  const assertion = `${signingInput}.${base64UrlEncode(sig)}`;

  const tokenResp = await fetchFn(GOOGLE_TOKEN_URL, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion,
    }),
  });
  if (!tokenResp.ok) {
    throw new Error(`FCM OAuth token exchange failed: HTTP ${tokenResp.status}`);
  }
  const data = await tokenResp.json();
  if (typeof data?.access_token !== "string" || data.access_token.length === 0) {
    throw new Error("FCM OAuth response missing access_token");
  }
  cachedFcmAccess = {
    token: data.access_token,
    projectId: sa.project_id,
    expiresAtMs: nowMs + 50 * 60 * 1000,
  };
  return cachedFcmAccess;
}

export function sanitizeCollapseId(raw) {
  if (typeof raw !== "string") return "";
  const normalized = raw.trim().replace(/\//g, "-");
  return /^[A-Za-z0-9._:-]{1,64}$/.test(normalized) ? normalized : "";
}

export function buildApnsRequest(pushToken, ciphertext, topic, jwt, collapseId = "") {
  const headers = {
    authorization: `bearer ${jwt}`,
    "apns-topic": topic,
    "apns-push-type": "alert",
    "apns-priority": "10",
    "content-type": "application/json",
  };
  const cid = sanitizeCollapseId(collapseId);
  if (cid) {
    headers["apns-collapse-id"] = cid;
  }
  return {
    url: `${APNS_PROD_HOST}/3/device/${encodeURIComponent(pushToken)}`,
    init: {
      method: "POST",
      headers,
      body: JSON.stringify({
        aps: {
          "mutable-content": 1,
          alert: {
            title: "rawtty",
            body: "Agent needs attention",
          },
          sound: "default",
        },
        ct: ciphertext,
      }),
    },
  };
}

export function buildFcmRequest(projectId, pushToken, ciphertext, accessToken, collapseId = "") {
  const cid = sanitizeCollapseId(collapseId);
  const android = { priority: "HIGH" };
  const data = { ct: ciphertext };
  if (cid) {
    android.collapse_key = cid;
    data.collapse_id = cid;
  }
  return {
    url: `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/messages:send`,
    init: {
      method: "POST",
      headers: {
        authorization: `Bearer ${accessToken}`,
        "content-type": "application/json",
      },
      // Data-only HIGH-priority message (NO `notification` block) so Android
      // `FirebaseMessagingService.onMessageReceived` runs while locked/backgrounded/swiped away.
      body: JSON.stringify({
        message: {
          token: pushToken,
          android,
          data,
        },
      }),
    },
  };
}

async function readBoundedJson(request) {
  const cl = request.headers.get("content-length");
  if (cl !== null) {
    const parsed = Number(cl);
    if (!Number.isFinite(parsed) || parsed < 0 || parsed > MAX_BODY_BYTES) {
      return { error: jsonResponse(413, { error: "payload_too_large" }) };
    }
  }
  if (!request.body) {
    return { error: jsonResponse(400, { error: "invalid_json" }) };
  }
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > MAX_BODY_BYTES) {
        await reader.cancel();
        return { error: jsonResponse(413, { error: "payload_too_large" }) };
      }
      chunks.push(value);
    }
  } catch {
    return { error: jsonResponse(400, { error: "invalid_body" }) };
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) {
    merged.set(c, offset);
    offset += c.byteLength;
  }
  try {
    const text = new TextDecoder().decode(merged);
    return { json: JSON.parse(text) };
  } catch {
    return { error: jsonResponse(400, { error: "invalid_json" }) };
  }
}

async function checkRateLimit(env, key) {
  // Fail closed when the Cloudflare rate-limiter binding is misconfigured.
  if (!env.PUSH_RATE_LIMITER || typeof env.PUSH_RATE_LIMITER.limit !== "function") {
    return jsonResponse(500, { error: "relay_not_configured" });
  }
  const outcome = await env.PUSH_RATE_LIMITER.limit({ key });
  if (!outcome?.success) {
    return jsonResponse(429, { error: "rate_limited" });
  }
  return null;
}

function jsonResponse(status, obj) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
    },
  });
}

export async function handleRequest(request, env, fetchFn = fetch) {
  const url = new URL(request.url);

  if (request.method === "GET" && url.pathname === "/health") {
    return jsonResponse(200, { ok: true, service: "rawtty-push-spike" });
  }

  const clientIp = request.headers.get("cf-connecting-ip") || "unknown";

  if (request.method === "POST" && url.pathname === "/v1/seal") {
    const rlErr = await checkRateLimit(env, `seal:${clientIp}`);
    if (rlErr) return rlErr;
    const auth = request.headers.get("authorization") || "";
    if (
      !env.SEAL_BEARER_TOKEN ||
      !auth.startsWith("Bearer ") ||
      !(await constantTimeEqual(auth.slice(7), env.SEAL_BEARER_TOKEN))
    ) {
      return jsonResponse(401, { error: "unauthorized" });
    }

    const { json, error } = await readBoundedJson(request);
    if (error) return error;

    const { platform, push_token, device_id } = json || {};
    if (
      (platform !== "ios" && platform !== "android") ||
      typeof push_token !== "string" ||
      push_token.length < 8 ||
      push_token.length > 300 ||
      typeof device_id !== "string" ||
      device_id.length < 1 ||
      device_id.length > 128
    ) {
      return jsonResponse(400, { error: "invalid_seal_request" });
    }

    try {
      const handle = await sealHandle(env.HANDLE_SEAL_KEY_B64, {
        platform,
        push_token,
        device_id,
      });
      return jsonResponse(200, { handle });
    } catch {
      return jsonResponse(500, { error: "seal_failed" });
    }
  }

  if (request.method === "POST" && url.pathname === "/v1/push") {
    const rlIpErr = await checkRateLimit(env, `push-ip:${clientIp}`);
    if (rlIpErr) return rlIpErr;

    const { json, error } = await readBoundedJson(request);
    if (error) return error;

    const { handle, ciphertext, collapse_id } = json || {};
    if (
      typeof handle !== "string" ||
      handle.length < 24 ||
      typeof ciphertext !== "string" ||
      ciphertext.length < 4 ||
      ciphertext.length > MAX_CIPHERTEXT_CHARS
    ) {
      return jsonResponse(400, { error: "invalid_push_request" });
    }

    if (!env.HANDLE_SEAL_KEY_B64) {
      return jsonResponse(500, { error: "relay_not_configured" });
    }

    let unsealed;
    try {
      unsealed = await unsealHandle(env.HANDLE_SEAL_KEY_B64, handle);
    } catch {
      return jsonResponse(400, { error: "invalid_handle" });
    }

    const rlDevErr = await checkRateLimit(env, `push-dev:${unsealed.device_id}`);
    if (rlDevErr) return rlDevErr;

    if (unsealed.platform === "ios") {
      try {
        const jwt = await getApnsJwt(env);
        const topic = env.APNS_TOPIC || "io.nullhex.rawtty";
        const req = buildApnsRequest(unsealed.push_token, ciphertext, topic, jwt, collapse_id);
        const resp = await fetchFn(req.url, req.init);
        if (resp.status === 200) {
          return jsonResponse(200, { ok: true, platform: "ios" });
        }
        if (resp.status === 410) {
          return jsonResponse(410, { error: "unregistered", platform: "ios" });
        }
        return jsonResponse(502, {
          error: "apns_upstream_error",
          status: resp.status,
        });
      } catch {
        return jsonResponse(500, { error: "apns_dispatch_failed" });
      }
    }

    if (unsealed.platform === "android") {
      try {
        const { token, projectId } = await getFcmAccessToken(env, fetchFn);
        const req = buildFcmRequest(projectId, unsealed.push_token, ciphertext, token, collapse_id);
        const resp = await fetchFn(req.url, req.init);
        if (resp.ok) {
          return jsonResponse(200, { ok: true, platform: "android" });
        }
        const errText = await resp.text();
        if (errText.includes("UNREGISTERED")) {
          return jsonResponse(410, { error: "unregistered", platform: "android" });
        }
        return jsonResponse(502, {
          error: "fcm_upstream_error",
          status: resp.status,
        });
      } catch {
        return jsonResponse(500, { error: "fcm_dispatch_failed" });
      }
    }

    return jsonResponse(400, { error: "unsupported_platform" });
  }

  return jsonResponse(404, { error: "not_found" });
}

export default {
  async fetch(request, env) {
    return handleRequest(request, env);
  },
};
