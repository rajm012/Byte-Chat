import type { Request } from 'express';
import jwt from 'jsonwebtoken';
import { config } from '../config/index.js';

/**
 * Real client IP.
 *
 * Behind Cloudflare's proxy, req.ip is a Cloudflare edge address. Cloudflare
 * puts the visitor's address in CF-Connecting-IP, but that header can be
 * forged by anyone who reaches the server directly, so it is only trusted
 * when TRUST_CF_CONNECTING_IP=true (i.e. the origin only accepts traffic
 * from Cloudflare).
 */
export function getClientIp(req: Request): string {
  if (process.env.TRUST_CF_CONNECTING_IP === 'true') {
    const cfIp = req.headers['cf-connecting-ip'];
    if (typeof cfIp === 'string' && cfIp.length > 0) return cfIp;
  }
  return req.ip || req.socket.remoteAddress || 'unknown';
}

function getAccessToken(req: Request): string | undefined {
  const header = req.headers['authorization'];
  if (typeof header === 'string') {
    const [scheme, token] = header.split(' ');
    if (scheme?.toLowerCase() === 'bearer' && token) return token;
  }
  const cookie = req.cookies?.accessToken;
  return typeof cookie === 'string' && cookie ? cookie : undefined;
}

/**
 * Key used for rate limiting.
 *
 * Students on campus Wi-Fi or mobile carrier NAT often share one public IP,
 * so limiting by IP alone would make a whole hostel share one budget. Signed-in
 * requests are keyed by user ID (verified signature, so it cannot be spoofed);
 * everything else falls back to the client IP.
 */
export function getRateLimitKey(req: Request): string {
  if (req.user?.userId) return `user:${req.user.userId}`;

  const token = getAccessToken(req);
  if (token) {
    try {
      const decoded = jwt.verify(token, config.jwt.accessSecret) as { userId?: string };
      if (decoded?.userId) return `user:${decoded.userId}`;
    } catch {
      // Invalid or expired token: treat as anonymous.
    }
  }
  return `ip:${getClientIp(req)}`;
}
