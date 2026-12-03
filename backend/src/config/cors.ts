import { config } from './index.js';

/**
 * Single source of truth for allowed browser origins (HTTP API and Socket.IO).
 *
 * - FRONTEND_URL is always allowed.
 * - EXTRA_ALLOWED_ORIGINS (comma-separated) can add more, e.g. https://www.bytechat.in
 * - localhost origins are allowed only outside production.
 *
 * Wildcard tunnel domains (e.g. *.trycloudflare.com) are deliberately NOT allowed:
 * anyone can create such a subdomain, and with credentials enabled that would let
 * a third-party page make authenticated requests on behalf of a logged-in user.
 */
const allowedOrigins = new Set<string>(
  [
    config.cors.frontendUrl,
    ...(process.env.EXTRA_ALLOWED_ORIGINS ?? '').split(','),
    ...(config.server.nodeEnv === 'production'
      ? []
      : ['http://localhost:3000', 'https://localhost:3000', 'http://127.0.0.1:3000']),
  ]
    .map((origin) => origin.trim().replace(/\/+$/, ''))
    .filter(Boolean)
);

export function isAllowedOrigin(origin: string): boolean {
  return allowedOrigins.has(origin.replace(/\/+$/, ''));
}
