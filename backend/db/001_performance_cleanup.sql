-- 001: Remove database work that slows every write and does nothing useful.
--
-- Apply once, after 000_schema.sql:
--   psql "$DIRECT_URL" -v ON_ERROR_STOP=1 --single-transaction -f backend/db/001_performance_cleanup.sql
-- Every statement is safe to re-run.

SET search_path = public;

-- ---------------------------------------------------------------------------
-- 1. Expiry triggers that swept the whole table on every insert/update.
--    Before: each write to chat_requests / media_uploads / system_notifications
--    / user_blocks ran an UPDATE or DELETE over the entire table (and the
--    chat_requests and media_uploads ones re-fired themselves).
--    After: scheduled jobs do the sweep; an insert only clears the one expired
--    row that could block it through a unique index.
-- ---------------------------------------------------------------------------
DROP TRIGGER IF EXISTS check_expired_requests ON chat_requests;
DROP TRIGGER IF EXISTS trigger_expired_media ON media_uploads;
DROP TRIGGER IF EXISTS trigger_expire_notifications ON system_notifications;
DROP TRIGGER IF EXISTS trigger_unblock_expired ON user_blocks;

DROP FUNCTION IF EXISTS expire_old_requests();
DROP FUNCTION IF EXISTS delete_expired_media();
DROP FUNCTION IF EXISTS expire_old_notifications();
DROP FUNCTION IF EXISTS unblock_expired_users();

-- A new pending request must not collide with an old one for the same pair
-- that has expired but not been swept yet (idx_unique_pending_request).
CREATE OR REPLACE FUNCTION expire_stale_request_for_pair() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.status = 'pending' THEN
    UPDATE chat_requests
       SET status = 'expired', updated_at = NOW()
     WHERE sender_id = NEW.sender_id
       AND receiver_id = NEW.receiver_id
       AND request_type = NEW.request_type
       AND status = 'pending'
       AND expires_at <= NOW();
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS expire_stale_request_for_pair ON chat_requests;
CREATE TRIGGER expire_stale_request_for_pair
  BEFORE INSERT ON chat_requests
  FOR EACH ROW EXECUTE FUNCTION expire_stale_request_for_pair();

-- Re-blocking someone after a temporary block ran out must not hit the
-- UNIQUE (blocker_id, blocked_id) constraint.
CREATE OR REPLACE FUNCTION clear_expired_block_for_pair() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM user_blocks
   WHERE blocker_id = NEW.blocker_id
     AND blocked_id = NEW.blocked_id
     AND block_type = 'temporary'
     AND expires_at <= NOW();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS clear_expired_block_for_pair ON user_blocks;
CREATE TRIGGER clear_expired_block_for_pair
  BEFORE INSERT ON user_blocks
  FOR EACH ROW EXECUTE FUNCTION clear_expired_block_for_pair();

-- Scheduled sweeps (pg_cron). cron.schedule replaces a job with the same name.
SELECT cron.schedule('expire_chat_requests', '* * * * *',
  $$UPDATE public.chat_requests SET status = 'expired', updated_at = NOW() WHERE status = 'pending' AND expires_at <= NOW()$$);
SELECT cron.schedule('unblock_expired_users', '* * * * *',
  $$DELETE FROM public.user_blocks WHERE block_type = 'temporary' AND expires_at <= NOW()$$);
SELECT cron.schedule('expire_media_uploads', '*/5 * * * *',
  $$UPDATE public.media_uploads SET upload_status = 'deleted', updated_at = NOW(), access_url = NULL, thumbnail_url = NULL WHERE upload_status IN ('uploading', 'completed') AND expires_at <= NOW()$$);
SELECT cron.schedule('delete_expired_notifications', '*/5 * * * *',
  $$DELETE FROM public.system_notifications WHERE expires_at <= NOW()$$);

-- Partial indexes so the sweeps only look at rows that can expire.
CREATE INDEX IF NOT EXISTS idx_chat_requests_pending_expiry
  ON chat_requests (expires_at) WHERE status = 'pending';
CREATE INDEX IF NOT EXISTS idx_user_blocks_temporary_expiry
  ON user_blocks (expires_at) WHERE block_type = 'temporary';
CREATE INDEX IF NOT EXISTS idx_notifications_expiry
  ON system_notifications (expires_at) WHERE expires_at IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 2. Group messages: one message_status row per member per message.
--    Nothing reads these rows (group unread counts live in Redis), so a message
--    in a 300-member group wrote 300 useless rows. Direct chats keep theirs.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION create_message_status_for_participants() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  v_other_user_id UUID;
BEGIN
  IF NEW.conversation_id IS NOT NULL THEN
    SELECT CASE WHEN user1_id = NEW.sender_id THEN user2_id ELSE user1_id END
      INTO v_other_user_id
      FROM chat_conversations
     WHERE conversation_id = NEW.conversation_id;

    INSERT INTO message_status (message_id, user_id, status, delivered_at)
    VALUES (NEW.message_id, NEW.sender_id, 'sent', NOW())
    ON CONFLICT (message_id, user_id) DO NOTHING;

    IF v_other_user_id IS NOT NULL THEN
      INSERT INTO message_status (message_id, user_id, status)
      VALUES (NEW.message_id, v_other_user_id, 'sent')
      ON CONFLICT (message_id, user_id) DO NOTHING;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DELETE FROM message_status ms
 USING chat_messages cm
 WHERE ms.message_id = cm.message_id
   AND cm.group_id IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 3. "Promote an admin if none is left" ran on EVERY group_members update
--    (and twice when admin flags changed). Keep only the trigger limited to
--    deletes and admin/owner changes.
-- ---------------------------------------------------------------------------
DROP TRIGGER IF EXISTS auto_promote_on_admin_removal ON group_members;

-- ---------------------------------------------------------------------------
-- 4. Indexes that are exact duplicates of another index. Each one made every
--    insert/update do extra work without speeding up any query.
-- ---------------------------------------------------------------------------
DROP INDEX IF EXISTS idx_anon_identities_random;     -- = anonymous_identities_random_string_key
DROP INDEX IF EXISTS idx_chat_keys_conversation;     -- prefix of idx_chat_keys_composite
DROP INDEX IF EXISTS idx_chat_session_keys_grouping; -- prefix of chat_session_keys_unique_user_key
DROP INDEX IF EXISTS idx_conversations_user1;        -- prefix of idx_conversations_users_initiator
DROP INDEX IF EXISTS idx_group_bans_group;           -- prefix of group_bans_group_id_user_id_key
DROP INDEX IF EXISTS idx_group_members_group;        -- prefix of group_members_group_id_user_id_key
DROP INDEX IF EXISTS idx_group_session_keys_group;   -- prefix of group_session_keys_group_id_user_id_key
DROP INDEX IF EXISTS idx_message_reactions_message;  -- prefix of message_reactions_message_id_user_id_emoji_key
DROP INDEX IF EXISTS idx_message_status_message;     -- prefix of message_status_message_id_user_id_key
DROP INDEX IF EXISTS idx_message_status_user;        -- prefix of idx_message_status_user_message
DROP INDEX IF EXISTS idx_password_resets_token;      -- = user_password_resets_reset_token_key
DROP INDEX IF EXISTS idx_poll_options_poll;          -- prefix of poll_options_poll_id_option_text_key
DROP INDEX IF EXISTS idx_settings_user_id;           -- = user_settings_user_id_key
DROP INDEX IF EXISTS idx_user_blocks_blocker;        -- prefix of user_blocks_blocker_id_blocked_id_key
DROP INDEX IF EXISTS idx_user_keys_user;             -- = user_encryption_keys_user_id_key
DROP INDEX IF EXISTS idx_user_sessions_token;        -- = user_sessions_session_token_key
DROP INDEX IF EXISTS idx_user_verifications_token;   -- = user_verifications_verification_token_key
DROP INDEX IF EXISTS idx_users_roll_no;              -- = users_roll_no_key

-- ---------------------------------------------------------------------------
-- 5. Indexes on the busiest tables that no query uses. Besides the write cost,
--    an index on a column that changes (status, read_at, last_message_at)
--    stops Postgres from updating the row in place, so every read receipt and
--    every message's conversation update also rewrote index entries.
-- ---------------------------------------------------------------------------
DROP INDEX IF EXISTS idx_messages_deleted;
DROP INDEX IF EXISTS idx_messages_deleted_for_everyone;
DROP INDEX IF EXISTS idx_messages_type;
DROP INDEX IF EXISTS idx_message_status_status;
DROP INDEX IF EXISTS idx_message_status_read_at;
DROP INDEX IF EXISTS idx_message_status_delivered_at;
DROP INDEX IF EXISTS idx_conversations_accepted;
DROP INDEX IF EXISTS idx_conversations_blocked;
DROP INDEX IF EXISTS idx_conversations_last_message;

-- ---------------------------------------------------------------------------
-- 6. Login, signup and password reset look users up with UPPER(roll_no), which
--    cannot use the plain roll_no index, so each one scanned the users table.
-- ---------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_users_roll_no_upper ON users (UPPER(roll_no));

-- ---------------------------------------------------------------------------
-- 7. Foreign keys without an index: deleting the referenced row (a user, an
--    anonymous identity) had to scan the whole referencing table.
-- ---------------------------------------------------------------------------
ALTER TABLE chat_requests DROP CONSTRAINT IF EXISTS fk_chat_requests_anonymous_identity; -- duplicate of chat_requests_anonymous_identity_id_fkey

CREATE INDEX IF NOT EXISTS idx_conversations_anonymous_initiator ON chat_conversations (anonymous_initiator_id) WHERE anonymous_initiator_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_conversations_blocked_by ON chat_conversations (blocked_by_user_id) WHERE blocked_by_user_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_chat_requests_anonymous_identity ON chat_requests (anonymous_identity_id) WHERE anonymous_identity_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_group_members_anonymous_identity ON group_members (anonymous_identity_id) WHERE anonymous_identity_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_polls_cancelled_by ON polls (cancelled_by) WHERE cancelled_by IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_reports_resolved_by ON reports (resolved_by) WHERE resolved_by IS NOT NULL;

ANALYZE;
