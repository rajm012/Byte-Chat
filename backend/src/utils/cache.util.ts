import { redis } from '../lib/redis.js';

export const CACHE_TTL_SECONDS = {
  USER_PROFILE: 30 * 60,
  USER_SETTINGS: 30 * 60,
  USER_PUBLIC_KEYS: 30 * 60,
  USER_CONVERSATIONS: 15 * 60,
} as const;

export const cacheKeys = {
  userProfile: (userId: string) => `cache:user:profile:${userId}`,
  userProfileByRollNo: (rollNo: string) => `cache:user:profile:roll:${rollNo.toUpperCase()}`,
  userProfileStatus: (userId: string) => `cache:user:profile:status:${userId}`,
  userSettings: (userId: string) => `cache:user:settings:${userId}`,
  userConversations: (userId: string) => `cache:user:conversations:${userId}`,
  conversationPublicKeys: (conversationId: string) => `cache:e2ee:conversation:keys:${conversationId}`,
  groupPublicKeys: (groupId: string) => `cache:e2ee:group:keys:${groupId}`,
};

let cacheMetricsLoggerStarted = false;

// Hit/miss counts are kept in memory (they used to cost 3 Redis writes per
// lookup) and printed by startCacheMetricsLogger.
const cacheCounts = { lookups: 0, hit: 0, miss: 0, error: 0 };

type CacheLookupResult = 'hit' | 'miss' | 'error';

function readRedisInfoValue(info: string, key: string): string {
  const line = info.split('\n').find((entry) => entry.startsWith(`${key}:`));
  return line?.split(':')[1]?.trim() ?? 'unknown';
}

function trackCacheLookup(result: CacheLookupResult): void {
  cacheCounts.lookups += 1;
  cacheCounts[result] += 1;
}

export async function getCacheJSON<T>(key: string, _metricName = 'default'): Promise<T | null> {
  try {
    const raw = await redis.get(key);
    if (!raw) {
      trackCacheLookup('miss');
      return null;
    }
    trackCacheLookup('hit');
    return JSON.parse(raw) as T;
  } catch {
    trackCacheLookup('error');
    return null;
  }
}

export async function setCacheJSON<T>(key: string, value: T, ttlSeconds: number): Promise<void> {
  try {
    await redis.set(key, JSON.stringify(value), 'EX', ttlSeconds);
  } catch {
    // Fail open - cache issues should not block API responses
  }
}

export async function deleteCacheKeys(keys: string[]): Promise<void> {
  if (keys.length === 0) return;
  try {
    await redis.del(...keys);
  } catch {
    // Fail open - cache issues should not block API responses
  }
}

export async function invalidateUserProfileCache(userId: string, rollNo?: string): Promise<void> {
  const keys = [
    cacheKeys.userProfile(userId),
    cacheKeys.userProfileStatus(userId),
  ];

  if (rollNo) {
    keys.push(cacheKeys.userProfileByRollNo(rollNo));
  }

  await deleteCacheKeys(keys);
}

export function startCacheMetricsLogger(intervalMs = 5 * 60 * 1000): void {
  if (cacheMetricsLoggerStarted) return;
  cacheMetricsLoggerStarted = true;

  setInterval(async () => {
    try {
      const { lookups, hit: hits, miss: misses, error: errors } = cacheCounts;
      const hitRate = lookups > 0 ? ((hits / lookups) * 100).toFixed(2) : '0.00';
      const [memoryInfo, keyCount] = await Promise.all([
        redis.info('memory'),
        redis.dbsize(),
      ]);
      const usedMemoryHuman = readRedisInfoValue(memoryInfo, 'used_memory_human');

      console.log(
        `[CACHE_METRICS] lookups=${lookups} hits=${hits} misses=${misses} errors=${errors} hit_rate=${hitRate}% redis_keys=${keyCount} redis_memory=${usedMemoryHuman}`
      );
    } catch (error) {
      console.error('[CACHE_METRICS] Failed to read cache metrics:', error);
    }
  }, intervalMs);
}
