/**
 * Outbound email for Cookery: address confirmation and password reset.
 *
 * Every account gets a confirmation mail, whichever way it was created —
 * Apple and Google included. Their identity tokens do carry a verified
 * address, but Apple's private relay means the address on the account is
 * often not one the person reads, and an account whose owner has never
 * seen a message from us cannot be recovered when they change phones.
 *
 * The provider is chosen from what is configured, so a deployment with no
 * mail secret still works end to end:
 *
 *   RESEND_API_KEY set   -> Resend
 *   MAILCHANNELS_DOMAIN  -> MailChannels
 *   neither              -> 'log' mode: the mail is written to the Worker
 *                           log and the token comes back in the API
 *                           response, which is what the tests and a local
 *                           `wrangler dev` run against.
 *
 * 'log' mode returning the token is deliberate and is gated on the absence
 * of every mail secret. Configure a provider and the token stops appearing
 * in responses; see `deliverable()`.
 */

import { HttpError } from "./util.js";

const FROM_FALLBACK = "Cookery <no-reply@cookery.app>";

/** Whether this deployment can actually put a message in somebody's inbox. */
export function deliverable(env) {
  return Boolean(env.RESEND_API_KEY || env.MAILCHANNELS_DOMAIN);
}

function appBase(env) {
  return (env.PUBLIC_BASE_URL || "https://cookery-recipes.ceo-0ee.workers.dev").replace(/\/$/, "");
}

/**
 * Send one message. Never throws on a provider failure.
 *
 * A signup must not fail because the mail provider had a bad minute: the
 * account is real, the address is simply unconfirmed, and the app has a
 * "resend" path. The failure is logged and reported back as `sent: false`
 * so the caller can say so.
 */
export async function sendEmail(env, { to, subject, text, html }) {
  if (!to) return { sent: false, reason: "no recipient" };
  const from = env.MAIL_FROM || FROM_FALLBACK;

  if (env.RESEND_API_KEY) {
    try {
      const response = await fetch("https://api.resend.com/emails", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${env.RESEND_API_KEY}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ from, to: [to], subject, text, html: html || undefined }),
      });
      if (!response.ok) {
        const detail = await response.text();
        console.error("resend failed", response.status, detail.slice(0, 400));
        return { sent: false, reason: `resend ${response.status}` };
      }
      return { sent: true, provider: "resend" };
    } catch (error) {
      console.error("resend threw", error);
      return { sent: false, reason: "resend unreachable" };
    }
  }

  if (env.MAILCHANNELS_DOMAIN) {
    try {
      const response = await fetch("https://api.mailchannels.net/tx/v1/send", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          personalizations: [{ to: [{ email: to }] }],
          from: { email: `no-reply@${env.MAILCHANNELS_DOMAIN}`, name: "Cookery" },
          subject,
          content: [{ type: "text/plain", value: text }],
        }),
      });
      if (!response.ok) {
        console.error("mailchannels failed", response.status);
        return { sent: false, reason: `mailchannels ${response.status}` };
      }
      return { sent: true, provider: "mailchannels" };
    } catch (error) {
      console.error("mailchannels threw", error);
      return { sent: false, reason: "mailchannels unreachable" };
    }
  }

  console.log(`[mail:log] to=${to} subject=${subject}\n${text}`);
  return { sent: true, provider: "log" };
}

export async function sendVerification(env, { to, name, token }) {
  const link = `${appBase(env)}/auth/verify?token=${encodeURIComponent(token)}`;
  const greeting = name ? `Hi ${name},` : "Hi,";
  return sendEmail(env, {
    to,
    subject: "Confirm your Cookery email",
    text: [
      greeting,
      "",
      "Confirm this address to finish setting up your Cookery account:",
      link,
      "",
      "The link is good for 24 hours. If you didn't create a Cookery account, ignore this message.",
    ].join("\n"),
    html: `<p>${greeting}</p><p>Confirm this address to finish setting up your Cookery account:</p>
<p><a href="${link}">Confirm my email</a></p>
<p>The link is good for 24 hours. If you didn't create a Cookery account, ignore this message.</p>`,
  });
}

export async function sendPasswordReset(env, { to, name, token }) {
  const link = `${appBase(env)}/auth/reset?token=${encodeURIComponent(token)}`;
  const greeting = name ? `Hi ${name},` : "Hi,";
  return sendEmail(env, {
    to,
    subject: "Reset your Cookery password",
    text: [
      greeting,
      "",
      "Use this link to set a new password:",
      link,
      "",
      "The link is good for one hour and works once. If you didn't ask for this, nothing has changed.",
    ].join("\n"),
    html: `<p>${greeting}</p><p>Use this link to set a new password:</p>
<p><a href="${link}">Set a new password</a></p>
<p>The link is good for one hour and works once. If you didn't ask for this, nothing has changed.</p>`,
  });
}

export function requireMailConfigured(env) {
  if (!deliverable(env)) {
    throw new HttpError(503, "email is not configured on this deployment");
  }
}
