import type { Request, Response, NextFunction } from 'express';
import { pool } from '../lib/db.js';
import { ApiError } from '../utils/error.util.js';

// Users who passed the check recently. This middleware runs on every profile
// and anonymous-chat request; without the cache each one was a database query.
// Only verified, active users are cached, so a deactivation takes effect within
// VERIFIED_TTL_MS, and unverified or inactive users are always re-checked.
const VERIFIED_TTL_MS = 60_000;
const MAX_ENTRIES = 10_000;
const verifiedUntil = new Map<string, number>();

function isRecentlyVerified(userId: string): boolean {
  const until = verifiedUntil.get(userId);
  if (until === undefined) return false;
  if (until > Date.now()) return true;
  verifiedUntil.delete(userId);
  return false;
}

function rememberVerified(userId: string): void {
  if (verifiedUntil.size >= MAX_ENTRIES) verifiedUntil.clear();
  verifiedUntil.set(userId, Date.now() + VERIFIED_TTL_MS);
}

export const requireVerification = async (req: Request, res: Response, next: NextFunction) => {
  try {
    const userId = req.user?.userId;

    if (!userId) {
      throw new ApiError(401, 'Authentication required');
    }

    if (isRecentlyVerified(userId)) {
      return next();
    }

    const result = await pool.query(
      'SELECT is_verified, is_active FROM users WHERE user_id = $1',
      [userId]
    );

    if (result.rows.length === 0) {
      throw new ApiError(404, 'User not found');
    }

    const { is_verified, is_active } = result.rows[0];

    if (!is_active) {
      throw new ApiError(403, 'Account is deactivated. Please contact support.');
    }

    if (!is_verified) {
      throw new ApiError(403, 'Email verification required. Please verify your email to access this feature.');
    }

    rememberVerified(userId);
    next();
  } catch (error) {
    next(error);
  }
};
