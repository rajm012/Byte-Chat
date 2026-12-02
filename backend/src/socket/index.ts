import { Server as SocketServer, type Socket } from 'socket.io';
import type { Server as HTTPServer } from 'http';
import jwt from 'jsonwebtoken';
import { createAdapter } from '@socket.io/redis-adapter';
import { config } from '../config/index.js';
import { isAllowedOrigin } from '../config/cors.js';
import { query } from '../lib/db.js';
import { redis } from '../lib/redis.js';
import { getSession } from '../services/session.service.js';
import { addOnlineUser, removeOnlineUser, clearOnlineUsers } from '../services/presence.service.js';
import { getOfflineMessages } from '../services/offlineMessage.service.js';

/**
 * Socket layer.
 *
 * Built for a single backend instance: rooms live in Socket.IO's own in-memory
 * adapter, so an emit is a local operation with no Redis round trip. Set
 * SOCKET_REDIS_ADAPTER_ENABLED=true only when running several backend
 * instances behind a load balancer.
 */

interface JwtPayload {
  userId: string;
  rollNo: string;
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

let _io: SocketServer | null = null;
const multiNode = process.env.SOCKET_REDIS_ADAPTER_ENABLED === 'true';

function configureSocketRedisAdapter(io: SocketServer) {
  if (!multiNode) return;
  try {
    const pubClient = redis.duplicate();
    const subClient = redis.duplicate();
    pubClient.on('error', (err: unknown) => console.error('[Socket] Redis pub client error:', err));
    subClient.on('error', (err: unknown) => console.error('[Socket] Redis sub client error:', err));
    io.adapter(createAdapter(pubClient, subClient));
    console.log('[Socket] Redis adapter enabled (multi-instance mode)');
  } catch (error) {
    console.error('[Socket] Failed to enable Redis adapter, continuing without it:', error);
  }
}

function isUuid(value: unknown): value is string {
  return typeof value === 'string' && UUID_RE.test(value);
}

async function canAccessConversation(userId: string, conversationId: string): Promise<boolean> {
  const result = await query(
    `SELECT 1 FROM chat_conversations
     WHERE conversation_id = $1 AND (user1_id = $2 OR user2_id = $2)
     LIMIT 1`,
    [conversationId, userId]
  );
  return (result.rowCount ?? 0) > 0;
}

async function canAccessGroup(userId: string, groupId: string): Promise<boolean> {
  const result = await query(
    `SELECT 1 FROM group_members WHERE group_id = $1 AND user_id = $2 LIMIT 1`,
    [groupId, userId]
  );
  return (result.rowCount ?? 0) > 0;
}

async function getPresenceTargetIds(userId: string): Promise<{ conversationIds: string[]; groupIds: string[] }> {
  const [conversationResult, groupResult] = await Promise.all([
    query(
      `SELECT conversation_id FROM chat_conversations WHERE user1_id = $1 OR user2_id = $1`,
      [userId]
    ),
    query(`SELECT group_id FROM group_members WHERE user_id = $1`, [userId]),
  ]);

  return {
    conversationIds: conversationResult.rows.map((row: { conversation_id: string }) => String(row.conversation_id)),
    groupIds: groupResult.rows.map((row: { group_id: string }) => String(row.group_id)),
  };
}

async function broadcastPresence(userId: string, event: 'user-online' | 'user-offline') {
  const io = _io;
  if (!io) return;
  try {
    const { conversationIds, groupIds } = await getPresenceTargetIds(userId);
    const rooms = [
      ...conversationIds.map((id) => `conversation:${id}`),
      ...groupIds.map((id) => `group:${id}`),
    ];
    if (rooms.length > 0) {
      io.to(rooms).emit(event, { userId });
    }
  } catch (e) {
    console.error(`[Socket] Failed to broadcast ${event}:`, e);
  }
}

function localSocketCount(userId: string): number {
  return _io?.sockets.adapter.rooms.get(`user:${userId}`)?.size ?? 0;
}

function registerChatHandlers(socket: Socket, userId: string) {
  socket.on('join-conversation', async (conversationId: unknown) => {
    if (!isUuid(conversationId)) return;
    try {
      if (await canAccessConversation(userId, conversationId)) {
        socket.join(`conversation:${conversationId}`);
      } else {
        socket.emit('error', 'Not a participant of this conversation');
      }
    } catch (e) {
      console.error('[Socket] join-conversation failed:', e);
    }
  });

  socket.on('leave-conversation', (conversationId: unknown) => {
    if (typeof conversationId === 'string') socket.leave(`conversation:${conversationId}`);
  });

  socket.on('join-group', async (groupId: unknown) => {
    if (!isUuid(groupId)) return;
    try {
      if (await canAccessGroup(userId, groupId)) {
        socket.join(`group:${groupId}`);
      } else {
        socket.emit('error', 'Not a member of this group');
      }
    } catch (e) {
      console.error('[Socket] join-group failed:', e);
    }
  });

  socket.on('leave-group', (groupId: unknown) => {
    if (typeof groupId === 'string') socket.leave(`group:${groupId}`);
  });

  socket.on('poll-vote', (payload: { groupId?: string; pollId?: string; vote?: boolean }) => {
    const groupRoom = `group:${payload?.groupId}`;
    if (!socket.rooms.has(groupRoom)) return;
    socket.to(groupRoom).emit('poll-vote-cast', {
      pollId: payload.pollId,
      userId,
      vote: payload.vote,
    });
  });

  socket.on('typing', (payload: unknown) => {
    let chatId = '';
    let chatType: 'conversation' | 'group' = 'conversation';
    let isTyping = true;

    if (typeof payload === 'string') {
      chatId = payload;
    } else if (payload && typeof payload === 'object') {
      const p = payload as Record<string, unknown>;
      chatId = String(p.chatId || p.conversationId || p.groupId || '');
      chatType = p.chatType === 'group' || p.groupId ? 'group' : 'conversation';
      isTyping = p.isTyping !== undefined ? Boolean(p.isTyping) : true;
    }

    const roomName = `${chatType}:${chatId}`;
    // Only sockets that were allowed into the room may broadcast to it.
    if (!chatId || !socket.rooms.has(roomName)) return;

    socket.to(roomName).emit('user-typing', { chatId, userId, isTyping });
  });

  socket.on('message-read', (payload: { conversationId?: string; messageId?: string }) => {
    const roomName = `conversation:${payload?.conversationId}`;
    if (!socket.rooms.has(roomName)) return;
    socket.to(roomName).emit('message-status-updated', {
      messageId: payload.messageId,
      status: 'read',
      userId,
    });
  });
}

export function initializeSocket(httpServer: HTTPServer) {
  const io = new SocketServer(httpServer, {
    cors: {
      origin: (origin: string | undefined, callback: (err: Error | null, allow?: boolean) => void) => {
        if (!origin || isAllowedOrigin(origin)) {
          callback(null, true);
        } else {
          callback(new Error('Not allowed by CORS'));
        }
      },
      credentials: true,
    },
    // Notice dead mobile connections sooner than the 25s + 20s default.
    pingInterval: 20000,
    pingTimeout: 15000,
    // After a short network blip, restore rooms and replay missed events.
    connectionStateRecovery: {
      maxDisconnectionDuration: 2 * 60 * 1000,
      skipMiddlewares: true,
    },
  });

  configureSocketRedisAdapter(io);

  // Single-instance mode: the Redis online set mirrors live sockets, so
  // entries left over from a previous process must not survive a restart.
  if (!multiNode) {
    void clearOnlineUsers().catch((e) => console.error('[Socket] Failed to reset presence set:', e));
  }

  io.use(async (socket, next) => {
    try {
      const cookieHeader = socket.handshake.headers.cookie;
      const accessTokenCookie = cookieHeader
        ?.split(';')
        .map((part) => part.trim())
        .find((part) => part.startsWith('accessToken='))
        ?.slice('accessToken='.length);
      const token =
        socket.handshake.auth.token ||
        socket.handshake.headers.authorization?.split(' ')[1] ||
        accessTokenCookie;
      const sessionId = socket.handshake.auth.sessionId || socket.handshake.headers['x-session-id'];

      if (sessionId) {
        const session = await getSession(sessionId);
        if (session && session.userId) {
          socket.data.userId = session.userId;
          socket.data.sessionId = sessionId;
          return next();
        }
      }

      if (token) {
        const decoded = jwt.verify(token, config.jwt.accessSecret) as JwtPayload;
        socket.data.userId = decoded.userId;
        return next();
      }

      return next(new Error('Authentication error: No valid session or token provided'));
    } catch (error: any) {
      if (error?.name === 'TokenExpiredError') {
        return next(new Error('Token expired'));
      }
      return next(new Error('Invalid authentication'));
    }
  });

  io.on('connection', (socket) => {
    const userId: string = socket.data.userId;

    // Register handlers synchronously FIRST. Socket.IO drops events that
    // arrive before a handler exists, so any await before this point used to
    // lose the client's initial join-conversation / join-group.
    socket.join(`user:${userId}`);
    registerChatHandlers(socket, userId);

    socket.on('disconnect', () => {
      // By now the socket has already left `user:<id>`.
      if (localSocketCount(userId) > 0) return;
      void removeOnlineUser(userId).catch(() => {});
      void broadcastPresence(userId, 'user-offline');
    });

    // A recovered connection keeps its rooms and gets missed events replayed.
    if (socket.recovered) return;

    void (async () => {
      try {
        const firstConnection = localSocketCount(userId) === 1;
        await addOnlineUser(userId);
        if (firstConnection) {
          void broadcastPresence(userId, 'user-online');
        }

        const offlineMessages = await getOfflineMessages(userId);
        for (const msg of offlineMessages) {
          socket.emit('offline-messages', msg);
        }
      } catch (e) {
        console.error('[Socket] Post-connect setup failed:', e);
      }
    })();
  });

  _io = io;
  return io;
}

// Helper function to emit to specific user
export function emitToUser(io: SocketServer | null, userId: string, event: string, data: any): void;
export function emitToUser(userId: string, event: string, data: any): void;
export function emitToUser(ioOrUserId: SocketServer | null | string, userIdOrEvent: string, eventOrData: string | any, data?: any): void {
  if (typeof ioOrUserId === 'string') {
    _io?.to(`user:${ioOrUserId}`).emit(userIdOrEvent, eventOrData);
  } else {
    (ioOrUserId || _io)?.to(`user:${userIdOrEvent}`).emit(eventOrData, data);
  }
}

// Helper function to emit to conversation
export function emitToConversation(io: SocketServer | null, conversationId: string, event: string, data: any): void;
export function emitToConversation(conversationId: string, event: string, data: any): void;
export function emitToConversation(ioOrConvId: SocketServer | null | string, convIdOrEvent: string, eventOrData: string | any, data?: any): void {
  if (typeof ioOrConvId === 'string') {
    _io?.to(`conversation:${ioOrConvId}`).emit(convIdOrEvent, eventOrData);
  } else {
    (ioOrConvId || _io)?.to(`conversation:${convIdOrEvent}`).emit(eventOrData, data);
  }
}

// Helper function to emit to group
export function emitToGroup(io: SocketServer | null, groupId: string, event: string, data: any): void;
export function emitToGroup(groupId: string, event: string, data: any): void;
export function emitToGroup(ioOrGroupId: SocketServer | null | string, groupIdOrEvent: string, eventOrData: string | any, data?: any): void {
  if (typeof ioOrGroupId === 'string') {
    _io?.to(`group:${ioOrGroupId}`).emit(groupIdOrEvent, eventOrData);
  } else {
    (ioOrGroupId || _io)?.to(`group:${groupIdOrEvent}`).emit(eventOrData, data);
  }
}

// Check if user is online
export async function isUserOnline(userId: string): Promise<boolean> {
  if (!multiNode) {
    return localSocketCount(userId) > 0;
  }
  const sockets = await _io?.in(`user:${userId}`).fetchSockets();
  return (sockets?.length ?? 0) > 0;
}

/** Batch variant: the subset of userIds that currently have a live socket. */
export async function getOnlineUserIds(userIds: string[]): Promise<Set<string>> {
  const online = new Set<string>();
  if (!multiNode) {
    for (const id of userIds) {
      if (localSocketCount(id) > 0) online.add(id);
    }
    return online;
  }
  const checks = await Promise.all(userIds.map(async (id) => [id, await isUserOnline(id)] as const));
  for (const [id, isOnline] of checks) if (isOnline) online.add(id);
  return online;
}
