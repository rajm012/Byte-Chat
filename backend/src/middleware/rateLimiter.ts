import type { Request, Response, NextFunction } from "express";
import { redis } from "../lib/redis.js";
import { ApiError } from "../utils/error.util.js";
import { getRateLimitKey } from "./clientKey.js";

const LIMIT = 100;
const WINDOW_SECONDS = 60;

/**
 * Per-endpoint rate limit backed by a Redis counter.
 * Key format: rate_limit:{user:<id> | ip:<addr>}:{endpoint}:{minute}
 *
 * This runs before the auth middleware, so req.user is not set yet;
 * getRateLimitKey verifies the access token itself so signed-in users get
 * their own budget instead of sharing one per IP address.
 */
export async function rateLimiter(req: Request, res: Response, next: NextFunction) {
    const clientKey = getRateLimitKey(req);
    const endpoint = req.path;
    const minute = Math.floor(Date.now() / 60000);

    const key = `rate_limit:${clientKey}:${endpoint}:${minute}`;

    try {
        // INCR and EXPIRE in one round trip.
        const results = await redis.multi().incr(key).expire(key, WINDOW_SECONDS, "NX").exec();
        const count = Number(results?.[0]?.[1] ?? 0);

        if (count > LIMIT) {
            return next(new ApiError(429, "Too many requests. Please try again later."));
        }

        next();
    } catch (error) {
        console.error("Rate limiter error:", error);
        // Fail open if Redis is down.
        next();
    }
}
