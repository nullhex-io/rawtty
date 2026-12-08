import assert from "node:assert/strict";
import { beforeEach, test } from "node:test";
import {
  base64UrlEncode,
  handleRequest,
  resetCachesForTest,
  sealHandle,
  unsealHandle,
} from "../src/index.mjs";

const SEAL_KEY = base64UrlEncode(new Uint8Array(32).fill(0x5a));

async function generateTestEcPem() {
  const kp = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  const pkcs8 = new Uint8Array(await crypto.subtle.exportKey("pkcs8", kp.privateKey));
  let bin = "";
  for (const b of pkcs8) bin += String.fromCharCode(b);
  return `-----BEGIN PRIVATE KEY-----\n${btoa(bin)}\n-----END PRIVATE KEY-----`;
}

async function generateTestRsaPem() {
  const kp = await crypto.subtle.generateKey(
    {
      name: "RSASSA-PKCS1-v1_5",
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: "SHA-256",
    },
    true,
    ["sign", "verify"],
  );
  const pkcs8 = new Uint8Array(await crypto.subtle.exportKey("pkcs8", kp.privateKey));
  let bin = "";
  for (const b of pkcs8) bin += String.fromCharCode(b);
  return `-----BEGIN PRIVATE KEY-----\n${btoa(bin)}\n-----END PRIVATE KEY-----`;
}

beforeEach(() => {
  resetCachesForTest();
});

test("seal and unseal handle round-trip and tamper rejection", async () => {
  const handle = await sealHandle(SEAL_KEY, {
    platform: "ios",
    push_token: "deadbeef0123456789",
    device_id: "ios-duo-1",
  });
  const unsealed = await unsealHandle(SEAL_KEY, handle);
  assert.deepEqual(unsealed, {
    platform: "ios",
    push_token: "deadbeef0123456789",
    device_id: "ios-duo-1",
  });

  const tampered = handle.slice(0, -2) + (handle.endsWith("AA") ? "BB" : "AA");
  await assert.rejects(() => unsealHandle(SEAL_KEY, tampered));
});

test("/v1/seal enforces bearer auth and /v1/push enforces 2 KiB cap and rate limit", async () => {
  const env = {
    HANDLE_SEAL_KEY_B64: SEAL_KEY,
    SEAL_BEARER_TOKEN: "test-spike-secret",
    PUSH_RATE_LIMITER: { limit: async () => ({ success: true }) },
  };

  const unauth = await handleRequest(
    new Request("https://relay.example/v1/seal", {
      method: "POST",
      body: JSON.stringify({
        platform: "ios",
        push_token: "abcdef123456",
        device_id: "d1",
      }),
    }),
    env,
  );
  assert.equal(unauth.status, 401);

  const oversized = await handleRequest(
    new Request("https://relay.example/v1/push", {
      method: "POST",
      body: JSON.stringify({ handle: "x".repeat(30), ciphertext: "a".repeat(2500) }),
    }),
    env,
  );
  assert.equal(oversized.status, 413);

  const rlEnv = {
    ...env,
    PUSH_RATE_LIMITER: { limit: async () => ({ success: false }) },
  };
  const limited = await handleRequest(
    new Request("https://relay.example/v1/push", {
      method: "POST",
      body: JSON.stringify({ handle: "x".repeat(30), ciphertext: "abcd" }),
    }),
    rlEnv,
  );
  assert.equal(limited.status, 429);

  const missingRl = await handleRequest(
    new Request("https://relay.example/v1/push", {
      method: "POST",
      body: JSON.stringify({ handle: "x".repeat(30), ciphertext: "abcd" }),
    }),
    { HANDLE_SEAL_KEY_B64: SEAL_KEY },
  );
  assert.equal(missingRl.status, 500);
});

test("/v1/push dispatches production APNs alert with mutable-content and maps 410", async () => {
  const apnsPem = await generateTestEcPem();
  const env = {
    HANDLE_SEAL_KEY_B64: SEAL_KEY,
    SEAL_BEARER_TOKEN: "tok",
    APNS_KEY_P8: apnsPem,
    APNS_KEY_ID: "KEY1234567",
    APNS_TEAM_ID: "6V5RB8BBLZ",
    APNS_TOPIC: "io.nullhex.rawtty",
    PUSH_RATE_LIMITER: { limit: async () => ({ success: true }) },
  };
  const handle = await sealHandle(SEAL_KEY, {
    platform: "ios",
    push_token: "0123456789abcdef",
    device_id: "ios-1",
  });

  let captured;
  const mockFetch = async (url, init) => {
    captured = { url, init };
    return new Response("", { status: 200 });
  };

  const resp = await handleRequest(
    new Request("https://relay.example/v1/push", {
      method: "POST",
      body: JSON.stringify({ handle, ciphertext: "ENCRYPTED_CT" }),
    }),
    env,
    mockFetch,
  );
  assert.equal(resp.status, 200);
  assert.equal(captured.url, "https://api.push.apple.com/3/device/0123456789abcdef");
  assert.equal(captured.init.headers["apns-topic"], "io.nullhex.rawtty");
  assert.equal(captured.init.headers["apns-push-type"], "alert");
  assert.equal(captured.init.headers["apns-priority"], "10");
  const body = JSON.parse(captured.init.body);
  assert.equal(body.aps["mutable-content"], 1);
  assert.equal(body.aps.alert.body, "Agent needs attention");
  assert.equal(body.ct, "ENCRYPTED_CT");

  // APNs 410 -> relay 410
  const goneResp = await handleRequest(
    new Request("https://relay.example/v1/push", {
      method: "POST",
      body: JSON.stringify({ handle, ciphertext: "ENCRYPTED_CT" }),
    }),
    env,
    async () => new Response('{"reason":"Unregistered"}', { status: 410 }),
  );
  assert.equal(goneResp.status, 410);
});

test("/v1/push dispatches data-only HIGH-priority FCM v1 (no notification block) and maps UNREGISTERED to 410", async () => {
  const rsaPem = await generateTestRsaPem();
  const env = {
    HANDLE_SEAL_KEY_B64: SEAL_KEY,
    PUSH_RATE_LIMITER: { limit: async () => ({ success: true }) },
    FCM_SERVICE_ACCOUNT_JSON: JSON.stringify({
      project_id: "rawtty-dev",
      client_email: "fcm@rawtty-dev.iam.gserviceaccount.com",
      private_key: rsaPem,
    }),
  };
  const handle = await sealHandle(SEAL_KEY, {
    platform: "android",
    push_token: "fcm-device-token-123",
    device_id: "android-1",
  });

  let fcmCall;
  const mockFetch = async (url, init) => {
    if (url.includes("oauth2.googleapis.com")) {
      return new Response(JSON.stringify({ access_token: "ya29.test" }), {
        status: 200,
      });
    }
    fcmCall = { url, init };
    return new Response(JSON.stringify({ name: "projects/rawtty-dev/messages/1" }), {
      status: 200,
    });
  };

  const resp = await handleRequest(
    new Request("https://relay.example/v1/push", {
      method: "POST",
      body: JSON.stringify({ handle, ciphertext: "ANDROID_CT" }),
    }),
    env,
    mockFetch,
  );
  assert.equal(resp.status, 200);
  assert.equal(
    fcmCall.url,
    "https://fcm.googleapis.com/v1/projects/rawtty-dev/messages:send",
  );
  const fcmBody = JSON.parse(fcmCall.init.body);
  assert.equal(fcmBody.message.android.priority, "HIGH");
  assert.equal(fcmBody.message.data.ct, "ANDROID_CT");
  assert.equal(fcmBody.message.notification, undefined);

  // FCM UNREGISTERED -> relay 410
  const unregResp = await handleRequest(
    new Request("https://relay.example/v1/push", {
      method: "POST",
      body: JSON.stringify({ handle, ciphertext: "ANDROID_CT" }),
    }),
    env,
    async (url) => {
      if (url.includes("oauth2.googleapis.com")) {
        return new Response(JSON.stringify({ access_token: "ya29.test" }), {
          status: 200,
        });
      }
      return new Response(
        JSON.stringify({
          error: { code: 404, details: [{ errorCode: "UNREGISTERED" }] },
        }),
        { status: 404 },
      );
    },
  );
  assert.equal(unregResp.status, 410);
});
