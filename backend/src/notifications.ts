import { initializeApp, cert, getApps } from "firebase-admin/app";
import { getMessaging } from "firebase-admin/messaging";
import { pool } from "./db.js";

function firebaseReady() {
  if (getApps().length) return true;
  const raw = process.env.FIREBASE_SERVICE_ACCOUNT_JSON;
  if (!raw) return false;
  initializeApp({ credential: cert(JSON.parse(raw)) });
  return true;
}

export async function notifyUser(userId: string, title: string, body: string, data: Record<string,string> = {}) {
  const result = await pool.query("select token from device_tokens where user_id=$1 and enabled=true", [userId]);
  const tokens = result.rows.map((r:any)=>r.token);
  if (!tokens.length || !firebaseReady()) return { sent: 0, configured: firebaseReady() };
  const response = await getMessaging().sendEachForMulticast({
    tokens, notification: { title, body }, data,
    android: { priority: "high", notification: { channelId: "track_driver_warnings_v1", sound: "default", defaultSound: true, defaultVibrateTimings: true } }
  });
  const invalid: string[] = [];
  response.responses.forEach((r,i)=>{ if (!r.success && ["messaging/registration-token-not-registered","messaging/invalid-registration-token"].includes(r.error?.code ?? "")) invalid.push(tokens[i]); });
  if (invalid.length) await pool.query("update device_tokens set enabled=false where token = any($1::text[])",[invalid]);
  return { sent: response.successCount, failed: response.failureCount, configured: true };
}
