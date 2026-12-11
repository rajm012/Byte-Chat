-- ByteChat database schema (baseline).
-- Exported from the production database on 2026-12-11. Apply to an empty Supabase project:
--   psql "$DIRECT_URL" -v ON_ERROR_STOP=1 --single-transaction -f backend/db/000_schema.sql
-- Then apply the numbered migrations in order. See backend/db/README.md.

--
-- PostgreSQL database dump
--


-- Dumped from database version 17.6
-- Dumped by pg_dump version 19.0 (Ubuntu 19.0-2.pgdg24.04+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--



--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--



--
-- Name: after_unblock_sync(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.after_unblock_sync() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  UPDATE chat_conversations
  SET is_blocked = FALSE,
      blocked_by_user_id = NULL,
      updated_at = NOW()
  WHERE user1_id = LEAST(OLD.blocker_id, OLD.blocked_id)
    AND user2_id = GREATEST(OLD.blocker_id, OLD.blocked_id);

  RETURN OLD;
END;
$$;


--
-- Name: block_user(uuid, uuid, character varying, timestamp with time zone, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.block_user(p_blocker_id uuid, p_blocked_id uuid, p_block_type character varying DEFAULT 'permanent'::character varying, p_expires_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_reason text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_block_id UUID;
    v_already_blocked BOOLEAN;
BEGIN
    -- Check if already blocked
    SELECT is_user_blocked(p_blocker_id, p_blocked_id) INTO v_already_blocked;
    
    IF v_already_blocked THEN
        RAISE EXCEPTION 'User is already blocked';
    END IF;
    
    -- Validate temporary block has expiry
    IF p_block_type = 'temporary' AND p_expires_at IS NULL THEN
        RAISE EXCEPTION 'Temporary blocks must have expiry date';
    END IF;
    
    -- Create block
    INSERT INTO user_blocks (
        blocker_id,
        blocked_id,
        block_type,
        expires_at,
        reason
    ) VALUES (
        p_blocker_id,
        p_blocked_id,
        p_block_type,
        p_expires_at,
        p_reason
    )
    ON CONFLICT (blocker_id, blocked_id) 
    DO UPDATE SET 
        block_type = EXCLUDED.block_type,
        expires_at = EXCLUDED.expires_at,
        reason = EXCLUDED.reason,
        created_at = NOW()
    RETURNING block_id INTO v_block_id;
    
    -- Close any existing conversations
    UPDATE chat_conversations 
    SET is_blocked = TRUE,
        blocked_by_user_id = p_blocker_id
    WHERE (user1_id = p_blocker_id AND user2_id = p_blocked_id)
       OR (user1_id = p_blocked_id AND user2_id = p_blocker_id)
    AND is_blocked = FALSE;
    
    -- Reject any pending chat requests
    UPDATE chat_requests 
    SET status = 'blocked'
    WHERE (sender_id = p_blocker_id AND receiver_id = p_blocked_id)
       OR (sender_id = p_blocked_id AND receiver_id = p_blocker_id)
    AND status = 'pending';
    
    RETURN v_block_id;
END;
$$;


--
-- Name: can_chat(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_chat(p_user1_id uuid, p_user2_id uuid) RETURNS boolean
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_blocked BOOLEAN;
BEGIN
    -- Check if either user blocked the other
    SELECT EXISTS (
        SELECT 1 FROM user_blocks 
        WHERE (blocker_id = p_user1_id AND blocked_id = p_user2_id)
           OR (blocker_id = p_user2_id AND blocked_id = p_user1_id)
    ) INTO v_blocked;
    
    RETURN NOT v_blocked;
END;
$$;


--
-- Name: can_view_message(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_view_message(p_message_id uuid, p_user_id uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_message RECORD;
    v_is_member BOOLEAN;
    v_is_conversation_participant BOOLEAN;
BEGIN
    -- Get message details
    SELECT conversation_id, group_id, sender_id INTO v_message
    FROM chat_messages 
    WHERE message_id = p_message_id;
    
    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;
    
    -- Check personal conversation
    IF v_message.conversation_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM chat_conversations 
            WHERE conversation_id = v_message.conversation_id
            AND (user1_id = p_user_id OR user2_id = p_user_id)
        ) INTO v_is_conversation_participant;
        
        RETURN v_is_conversation_participant;
    END IF;
    
    -- Check group membership
    IF v_message.group_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM group_members 
            WHERE group_id = v_message.group_id
            AND user_id = p_user_id
        ) INTO v_is_member;
        
        RETURN v_is_member;
    END IF;
    
    RETURN FALSE;
END;
$$;


--
-- Name: cast_vote(uuid, uuid, boolean, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cast_vote(p_poll_id uuid, p_user_id uuid, p_vote_value boolean, p_anonymous_identity_id uuid DEFAULT NULL::uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_vote_id UUID;
    v_poll_status VARCHAR;
    v_is_group_member BOOLEAN;
    v_anonymous_owner UUID;
    v_anonymous_identities_exists BOOLEAN;
BEGIN
    -- Check poll status
    SELECT status INTO v_poll_status
    FROM polls WHERE poll_id = p_poll_id;
    
    IF v_poll_status != 'active' THEN
        RAISE EXCEPTION 'Cannot vote on inactive poll';
    END IF;
    
    -- Check if voting anonymously
    IF p_anonymous_identity_id IS NOT NULL THEN
        -- Check if anonymous_identities table exists
        SELECT EXISTS (
            SELECT FROM information_schema.tables 
            WHERE table_schema = 'public' 
            AND table_name = 'anonymous_identities'
        ) INTO v_anonymous_identities_exists;
        
        IF v_anonymous_identities_exists THEN
            -- Verify anonymous identity belongs to user
            SELECT user_id INTO v_anonymous_owner
            FROM anonymous_identities 
            WHERE identity_id = p_anonymous_identity_id;
            
            IF v_anonymous_owner != p_user_id THEN
                RAISE EXCEPTION 'Anonymous identity does not belong to user';
            END IF;
            
            -- Check if user is group member (using anonymous identity's group)
            SELECT EXISTS (
                SELECT 1 FROM polls p
                JOIN group_members gm ON p.group_id = gm.group_id
                JOIN anonymous_identities ai ON gm.group_id = ai.group_id
                WHERE p.poll_id = p_poll_id
                AND ai.identity_id = p_anonymous_identity_id
                AND ai.user_id = p_user_id
            ) INTO v_is_group_member;
        ELSE
            RAISE EXCEPTION 'Cannot vote anonymously: anonymous identities not available';
        END IF;
    ELSE
        -- Check if user is group member
        SELECT EXISTS (
            SELECT 1 FROM polls p
            JOIN group_members gm ON p.group_id = gm.group_id
            WHERE p.poll_id = p_poll_id
            AND gm.user_id = p_user_id
        ) INTO v_is_group_member;
    END IF;
    
    IF NOT v_is_group_member THEN
        RAISE EXCEPTION 'User is not a member of the group';
    END IF;
    
    -- Cast vote
    INSERT INTO votes (poll_id, user_id, anonymous_identity_id, vote_value)
    VALUES (p_poll_id, 
            CASE WHEN p_anonymous_identity_id IS NULL THEN p_user_id ELSE NULL END,
            p_anonymous_identity_id,
            p_vote_value)
    ON CONFLICT (poll_id, COALESCE(user_id, anonymous_identity_id)) 
    DO UPDATE SET 
        vote_value = EXCLUDED.vote_value,
        voted_at = NOW()
    RETURNING vote_id INTO v_vote_id;
    
    RETURN v_vote_id;
END;
$$;


--
-- Name: check_and_expire_polls(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_and_expire_polls() RETURNS TABLE(poll_id uuid, old_status character varying, new_status character varying, decision_method text)
    LANGUAGE plpgsql
    AS $$
BEGIN
    RETURN QUERY
    UPDATE polls
    SET status =
        CASE
            WHEN votes_for > votes_against THEN 'passed'
            WHEN votes_for < votes_against THEN 'failed'
            ELSE CASE
                    WHEN random() < 0.5 THEN 'passed'
                    ELSE 'failed'
                 END
        END,
        updated_at = NOW()
    WHERE status = 'active'
    AND expires_at <= NOW()
    RETURNING
        polls.poll_id,
        'active'::VARCHAR,
        polls.status,
        CASE
            WHEN votes_for > votes_against THEN 'majority_for'
            WHEN votes_for < votes_against THEN 'majority_against'
            ELSE 'coin_flip'
        END;
END;
$$;


--
-- Name: complete_media_upload(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.complete_media_upload(p_media_id uuid, p_access_url text, p_thumbnail_url text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    UPDATE media_uploads 
    SET upload_status = 'completed',
        access_url = p_access_url,
        thumbnail_url = p_thumbnail_url,
        updated_at = NOW()
    WHERE media_id = p_media_id
    AND upload_status = 'uploading';
    
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Media not found or not in uploading status';
    END IF;
END;
$$;


--
-- Name: create_conversation_on_accept(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_conversation_on_accept() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    chat_conversations_exists BOOLEAN;
    system_notifications_exists BOOLEAN;
BEGIN
    IF NEW.status = 'accepted' AND OLD.status != 'accepted' THEN
        SELECT EXISTS (SELECT FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'chat_conversations') INTO chat_conversations_exists;
        
        IF chat_conversations_exists THEN
            INSERT INTO chat_conversations (user1_id, user2_id, is_anonymous, anonymous_initiator_id, is_accepted)
            VALUES (
                LEAST(NEW.sender_id, NEW.receiver_id),
                GREATEST(NEW.sender_id, NEW.receiver_id),
                NEW.request_type = 'anonymous',
                CASE WHEN NEW.request_type = 'anonymous' THEN NEW.sender_id ELSE NULL END,
                TRUE
            )
            ON CONFLICT (user1_id, user2_id) 
            DO UPDATE SET 
                is_accepted = TRUE,
                is_anonymous = NEW.request_type = 'anonymous',
                anonymous_initiator_id = CASE WHEN NEW.request_type = 'anonymous' THEN NEW.sender_id ELSE NULL END,
                updated_at = NOW();
        END IF;
        
        SELECT EXISTS (SELECT FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'system_notifications') INTO system_notifications_exists;
        
        IF system_notifications_exists THEN
            INSERT INTO system_notifications (user_id, notification_type, title, body, data)
            VALUES (
                NEW.sender_id,
                'chat_request',
                'Chat request accepted',
                'Your chat request has been accepted.',
                jsonb_build_object('request_id', NEW.request_id,'receiver_id', NEW.receiver_id,'accepted_at', NOW())
            );
        END IF;
    END IF;
    RETURN NEW;
END;
$$;


--
-- Name: create_media_upload(uuid, character varying, character varying, bigint, uuid, uuid, uuid, text, character varying, text, character varying); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_media_upload(p_user_id uuid, p_file_name character varying, p_file_type character varying, p_file_size bigint, p_conversation_id uuid DEFAULT NULL::uuid, p_group_id uuid DEFAULT NULL::uuid, p_message_id uuid DEFAULT NULL::uuid, p_storage_path text DEFAULT NULL::text, p_mime_type character varying DEFAULT NULL::character varying, p_file_key_encrypted text DEFAULT NULL::text, p_file_key_iv character varying DEFAULT NULL::character varying) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_media_id UUID;
    v_can_upload BOOLEAN;
    v_context_valid BOOLEAN;
    v_group_bans_exists BOOLEAN;
BEGIN
    
    -- Validate required parameters
    IF p_user_id IS NULL OR p_file_name IS NULL OR p_file_type IS NULL OR p_file_size IS NULL THEN
        RAISE EXCEPTION 'Required parameters missing: user_id, file_name, file_type, file_size';
    END IF;

    -- Validate context
    IF p_conversation_id IS NOT NULL THEN
        -- Check if conversation exists
        IF NOT EXISTS (
            SELECT 1 FROM chat_conversations 
            WHERE conversation_id = p_conversation_id
        ) THEN
            RAISE EXCEPTION 'Conversation does not exist';
        END IF;
        
        -- Check if user is part of conversation
        SELECT EXISTS (
            SELECT 1 FROM chat_conversations 
            WHERE conversation_id = p_conversation_id
            AND (user1_id = p_user_id OR user2_id = p_user_id)
        ) INTO v_can_upload;
        
        v_context_valid := TRUE;
    ELSIF p_group_id IS NOT NULL THEN
        -- Check if group exists
        IF NOT EXISTS (SELECT 1 FROM groups WHERE group_id = p_group_id) THEN
            RAISE EXCEPTION 'Group does not exist';
        END IF;
        
        -- Check if group_bans table exists
        SELECT EXISTS (
            SELECT FROM information_schema.tables 
            WHERE table_schema = 'public' 
            AND table_name = 'group_bans'
        ) INTO v_group_bans_exists;
        
        -- Check if user is group member with send permissions
        SELECT EXISTS (
            SELECT 1 FROM group_members 
            WHERE group_id = p_group_id
            AND user_id = p_user_id
            AND can_send_messages = TRUE
            AND NOT (
                v_group_bans_exists AND EXISTS (
                    SELECT 1 FROM group_bans 
                    WHERE group_id = p_group_id
                    AND user_id = p_user_id
                    AND (expires_at IS NULL OR expires_at > NOW())
                )
            )
        ) INTO v_can_upload;
        
        v_context_valid := TRUE;
    ELSE
        -- Profile picture or other non-chat media
        v_can_upload := TRUE;
        v_context_valid := TRUE;
    END IF;
    
    IF NOT v_context_valid THEN
        RAISE EXCEPTION 'Invalid media context';
    END IF;
    
    IF NOT v_can_upload THEN
        RAISE EXCEPTION 'User cannot upload media in this context';
    END IF;

    -- Validate storage_path
    IF p_storage_path IS NULL THEN
        RAISE EXCEPTION 'Storage path is required';
    END IF;
    
    -- Create media upload record
    INSERT INTO media_uploads (
        user_id,
        conversation_id,
        group_id,
        message_id,
        file_name,
        file_type,
        file_size,
        mime_type,
        storage_path,
        file_key_encrypted,
        file_key_iv,
        upload_status
    ) VALUES (
        p_user_id,
        p_conversation_id,
        p_group_id,
        p_message_id,
        p_file_name,
        p_file_type,
        p_file_size,
        p_mime_type,
        p_storage_path,
        p_file_key_encrypted,
        p_file_key_iv,
        'uploading'
    )
    RETURNING media_id INTO v_media_id;
    
    RETURN v_media_id;
END;
$$;


--
-- Name: create_message_status_for_participants(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_message_status_for_participants() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- Personal conversation
    IF NEW.conversation_id IS NOT NULL THEN
        -- Get the other user in conversation
        DECLARE
            v_other_user_id UUID;
        BEGIN
            SELECT 
                CASE 
                    WHEN user1_id = NEW.sender_id THEN user2_id
                    ELSE user1_id
                END INTO v_other_user_id
            FROM chat_conversations 
            WHERE conversation_id = NEW.conversation_id;
            
            -- Create status for sender (sent)
            INSERT INTO message_status (message_id, user_id, status, delivered_at)
            VALUES (NEW.message_id, NEW.sender_id, 'sent', NOW())
            ON CONFLICT (message_id, user_id) DO NOTHING;
            
            -- Create status for receiver (sent)
            IF v_other_user_id IS NOT NULL THEN
                INSERT INTO message_status (message_id, user_id, status)
                VALUES (NEW.message_id, v_other_user_id, 'sent')
                ON CONFLICT (message_id, user_id) DO NOTHING;
            END IF;
        END;
    
    -- Group conversation
    ELSIF NEW.group_id IS NOT NULL THEN
        -- Create status for sender (sent)
        INSERT INTO message_status (message_id, user_id, status, delivered_at)
        VALUES (NEW.message_id, NEW.sender_id, 'sent', NOW())
        ON CONFLICT (message_id, user_id) DO NOTHING;
        
        -- Create status for all group members except sender
        INSERT INTO message_status (message_id, user_id, status)
        SELECT NEW.message_id, gm.user_id, 'sent'
        FROM group_members gm
        WHERE gm.group_id = NEW.group_id
        AND gm.user_id != NEW.sender_id
        ON CONFLICT (message_id, user_id) DO NOTHING;
    END IF;
    
    RETURN NEW;
END;
$$;


--
-- Name: create_notification(uuid, character varying, character varying, text, jsonb, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_notification(p_user_id uuid, p_notification_type character varying, p_title character varying, p_body text, p_data jsonb DEFAULT NULL::jsonb, p_expires_in_days integer DEFAULT 30) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_notification_id UUID;
BEGIN
    INSERT INTO system_notifications (
        user_id,
        notification_type,
        title,
        body,
        data,
        expires_at
    ) VALUES (
        p_user_id,
        p_notification_type,
        p_title,
        p_body,
        p_data,
        NOW() + (p_expires_in_days || ' days')::INTERVAL
    )
    RETURNING notification_id INTO v_notification_id;
    
    RETURN v_notification_id;
END;
$$;


--
-- Name: create_poll(uuid, uuid, uuid, character varying, character varying, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_poll(p_group_id uuid, p_created_by uuid, p_target_user_id uuid, p_poll_type character varying, p_title character varying, p_description text DEFAULT NULL::text, p_duration_hours integer DEFAULT 6) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_poll_id UUID;
    v_group_members INTEGER;
    v_is_admin BOOLEAN;
    v_target_is_member BOOLEAN;
BEGIN
    -- Check if creator is admin
    SELECT EXISTS (
        SELECT 1 FROM group_members
        WHERE group_id = p_group_id
        AND user_id = p_created_by
        AND is_admin = TRUE
    ) INTO v_is_admin;

    IF NOT v_is_admin THEN
        RAISE EXCEPTION 'Only admins can create polls';
    END IF;

    -- Check target membership
    IF p_poll_type IN ('kick_member','make_admin','remove_admin','object_removal') THEN
        SELECT EXISTS (
            SELECT 1 FROM group_members
            WHERE group_id = p_group_id
            AND user_id = p_target_user_id
        ) INTO v_target_is_member;

        IF NOT v_target_is_member THEN
            RAISE EXCEPTION 'Target user is not a group member';
        END IF;
    END IF;

    -- Create poll (NO votes_required anymore)
    INSERT INTO polls (
        group_id,
        created_by,
        target_user_id,
        poll_type,
        title,
        description,
        expires_at
    )
    VALUES (
        p_group_id,
        p_created_by,
        p_target_user_id,
        p_poll_type,
        p_title,
        p_description,
        NOW() + (p_duration_hours || ' hours')::INTERVAL
    )
    RETURNING poll_id INTO v_poll_id;

    RETURN v_poll_id;
END;
$$;


--
-- Name: create_report(uuid, character varying, text, uuid, uuid, uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_report(p_reporter_user_id uuid, p_report_type character varying, p_description text, p_reported_user_id uuid DEFAULT NULL::uuid, p_reported_group_id uuid DEFAULT NULL::uuid, p_reported_message_id uuid DEFAULT NULL::uuid, p_evidence_urls text[] DEFAULT '{}'::text[]) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_report_id UUID;
    v_context_valid BOOLEAN;
BEGIN
    -- Validate context: must report at least one thing
    v_context_valid := (
        p_reported_user_id IS NOT NULL OR
        p_reported_group_id IS NOT NULL OR
        p_reported_message_id IS NOT NULL
    );
    
    IF NOT v_context_valid THEN
        RAISE EXCEPTION 'Must report a user, group, or message';
    END IF;
    
    -- Check if reporter is reporting themselves
    IF p_reported_user_id = p_reporter_user_id THEN
        RAISE EXCEPTION 'Cannot report yourself';
    END IF;
    
    -- Check if already reported (pending)
    IF EXISTS (
        SELECT 1 FROM reports 
        WHERE reporter_user_id = p_reporter_user_id
        AND (
            (reported_user_id = p_reported_user_id AND p_reported_user_id IS NOT NULL) OR
            (reported_group_id = p_reported_group_id AND p_reported_group_id IS NOT NULL) OR
            (reported_message_id = p_reported_message_id AND p_reported_message_id IS NOT NULL)
        )
        AND status = 'pending'
    ) THEN
        RAISE EXCEPTION 'Already reported this with a pending report';
    END IF;
    
    -- Create report
    INSERT INTO reports (
        reporter_user_id,
        reported_user_id,
        reported_group_id,
        reported_message_id,
        report_type,
        description,
        evidence_urls,
        status
    ) VALUES (
        p_reporter_user_id,
        p_reported_user_id,
        p_reported_group_id,
        p_reported_message_id,
        p_report_type,
        p_description,
        p_evidence_urls,
        'pending'
    )
    RETURNING report_id INTO v_report_id;
    
    -- Create notification for admins (simplified)
    -- In production, you'd have an admin notification system
    
    RETURN v_report_id;
END;
$$;


--
-- Name: delete_expired_media(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_expired_media() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- Soft delete expired media
    UPDATE media_uploads 
    SET upload_status = 'deleted',
        updated_at = NOW(),
        access_url = NULL,
        thumbnail_url = NULL
    WHERE upload_status IN ('uploading', 'completed')
    AND expires_at <= NOW();
    
    RETURN NEW;
END;
$$;


--
-- Name: enforce_single_active_key(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.enforce_single_active_key() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- Check if user already has a key (on insert)
    IF TG_OP = 'INSERT' THEN
        IF EXISTS (
            SELECT 1 FROM user_encryption_keys 
            WHERE user_id = NEW.user_id
        ) THEN
            RAISE EXCEPTION 'User already has an encryption key';
        END IF;
    END IF;
    
    RETURN NEW;
END;
$$;


--
-- Name: expire_old_notifications(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expire_old_notifications() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- Delete expired notifications
    DELETE FROM system_notifications 
    WHERE expires_at <= NOW();
    
    RETURN NEW;
END;
$$;


--
-- Name: expire_old_requests(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expire_old_requests() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    UPDATE chat_requests 
    SET status = 'expired',
        updated_at = NOW()
    WHERE status = 'pending'
    AND expires_at <= NOW();
    RETURN NEW;
END;
$$;


--
-- Name: fn_execute_passed_poll(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.fn_execute_passed_poll() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  -- Only trigger on transition to 'passed' and if not already executed
  IF NEW.status = 'passed'
     AND OLD.status IS DISTINCT FROM 'passed'
     AND NEW.is_executed = FALSE
  THEN
    CASE NEW.poll_type
      WHEN 'kick_member' THEN
        -- Remove the target from the group
        DELETE FROM group_members
        WHERE group_id = NEW.group_id
          AND user_id  = NEW.target_user_id;

        -- Record in bans
        INSERT INTO group_bans (group_id, user_id, banned_by, reason)
        VALUES (
          NEW.group_id,
          NEW.target_user_id,
          NEW.created_by,
          'Removed by group vote: ' || COALESCE(NEW.description, 'No reason provided')
        )
        ON CONFLICT (group_id, user_id) DO UPDATE
          SET reason     = EXCLUDED.reason,
              banned_by  = EXCLUDED.banned_by;

      WHEN 'make_admin' THEN
        -- Promote target user to admin
        UPDATE group_members
        SET is_admin = TRUE,
            can_add_members = TRUE,
            can_remove_members = TRUE,
            can_edit_group = TRUE

        WHERE group_id = NEW.group_id 
          AND user_id = NEW.target_user_id;

      WHEN 'remove_admin' THEN
        -- Demote target user from admin
        UPDATE group_members
        SET is_admin = FALSE,
            can_add_members = FALSE,
            can_remove_members = FALSE,
            can_edit_group = FALSE
            
        WHERE group_id = NEW.group_id 
          AND user_id = NEW.target_user_id;
          
      ELSE
        NULL;
    END CASE;

    -- Update poll execution status
    NEW.is_executed  := TRUE;
    NEW.executed_at  := NOW();
    NEW.updated_at   := NOW();
  END IF;

  RETURN NEW;
END;
$$;


--
-- Name: fn_update_poll_stats(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.fn_update_poll_stats() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN

  -- INSERT vote
  IF TG_OP = 'INSERT' THEN
    UPDATE polls
    SET
      votes_for = votes_for + CASE WHEN NEW.vote_value = TRUE THEN 1 ELSE 0 END,
      votes_against = votes_against + CASE WHEN NEW.vote_value = FALSE THEN 1 ELSE 0 END,
      total_voters = total_voters + 1,
      updated_at = NOW()
    WHERE poll_id = NEW.poll_id;
    RETURN NEW;
  END IF;

  -- DELETE vote
  IF TG_OP = 'DELETE' THEN
    UPDATE polls
    SET
      votes_for = votes_for - CASE WHEN OLD.vote_value = TRUE THEN 1 ELSE 0 END,
      votes_against = votes_against - CASE WHEN OLD.vote_value = FALSE THEN 1 ELSE 0 END,
      total_voters = total_voters - 1,
      updated_at = NOW()
    WHERE poll_id = OLD.poll_id;
    RETURN OLD;
  END IF;


  -- UPDATE vote
  IF TG_OP = 'UPDATE' THEN
    UPDATE polls
    SET
      votes_for =
        votes_for
        + CASE WHEN NEW.vote_value = TRUE THEN 1 ELSE 0 END
        - CASE WHEN OLD.vote_value = TRUE THEN 1 ELSE 0 END,
      votes_against =
        votes_against
        + CASE WHEN NEW.vote_value = FALSE THEN 1 ELSE 0 END
        - CASE WHEN OLD.vote_value = FALSE THEN 1 ELSE 0 END,
      updated_at = NOW()
    WHERE poll_id = NEW.poll_id;
    RETURN NEW;
  END IF;

  RETURN NULL;
END;

$$;


--
-- Name: generate_anonymous_string(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.generate_anonymous_string() RETURNS character varying
    LANGUAGE plpgsql
    AS $$
DECLARE
    random_str VARCHAR(50);
BEGIN
    -- Generate unique anonymous string: anon_random_timestamp
    random_str := 'anon_' || substring(md5(random()::text) from 1 for 8) || 
                  '_' || floor(extract(epoch from now()))::text;
    RETURN random_str;
END;
$$;


--
-- Name: generate_signed_url(uuid, uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.generate_signed_url(p_media_id uuid, p_user_id uuid, p_expires_in_minutes integer DEFAULT 60) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_media RECORD;
    v_can_access BOOLEAN;
BEGIN
    -- Get media details
    SELECT * INTO v_media
    FROM media_uploads 
    WHERE media_id = p_media_id
    AND upload_status = 'completed'
    AND (expires_at IS NULL OR expires_at > NOW());
    
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    
    -- Check access permissions
    v_can_access := FALSE;
    
    IF v_media.user_id = p_user_id THEN
        v_can_access := TRUE;
    ELSIF v_media.conversation_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM chat_conversations 
            WHERE conversation_id = v_media.conversation_id
            AND (user1_id = p_user_id OR user2_id = p_user_id)
        ) INTO v_can_access;
    ELSIF v_media.group_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM group_members 
            WHERE group_id = v_media.group_id
            AND user_id = p_user_id
        ) INTO v_can_access;
    END IF;
    
    IF NOT v_can_access THEN
        RETURN NULL;
    END IF;
    
    -- In production, integrate with S3/Cloudinary signed URL generation
    -- For now, return the access_url if it exists
    RETURN v_media.access_url;
END;
$$;


--
-- Name: get_active_polls(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_active_polls(p_group_id uuid) RETURNS TABLE(poll_id uuid, created_by uuid, target_user_id uuid, poll_type character varying, title character varying, description text, votes_for integer, votes_against integer, total_voters integer, status character varying, created_at timestamp with time zone, expires_at timestamp with time zone, time_remaining interval, creator_name character varying, target_name character varying, has_voted boolean)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    current_user_id UUID;
BEGIN
    current_user_id := auth.uid()::UUID;

    RETURN QUERY
    SELECT
        p.poll_id,
        p.created_by,
        p.target_user_id,
        p.poll_type,
        p.title,
        p.description,
        p.votes_for,
        p.votes_against,
        p.total_voters,
        p.status,
        p.created_at,
        p.expires_at,
        p.expires_at - NOW(),
        uc.name,
        ut.name,
        EXISTS (
            SELECT 1
            FROM votes v
            WHERE v.poll_id = p.poll_id
            AND v.user_id = current_user_id
        )
    FROM polls p
    JOIN users uc ON p.created_by = uc.user_id
    LEFT JOIN users ut ON p.target_user_id = ut.user_id
    WHERE p.group_id = p_group_id
    AND p.status = 'active'
    ORDER BY p.expires_at ASC;
END;
$$;


--
-- Name: get_audit_logs(timestamp with time zone, timestamp with time zone, uuid, character varying, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_audit_logs(p_start_date timestamp with time zone DEFAULT (now() - '30 days'::interval), p_end_date timestamp with time zone DEFAULT now(), p_user_id uuid DEFAULT NULL::uuid, p_action_type character varying DEFAULT NULL::character varying, p_limit integer DEFAULT 100, p_offset integer DEFAULT 0) RETURNS TABLE(log_id uuid, user_id uuid, user_name character varying, user_roll_no character varying, action_type character varying, entity_type character varying, entity_id uuid, ip_address inet, user_agent text, created_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        al.log_id,
        al.user_id,
        u.name as user_name,
        u.roll_no as user_roll_no,
        al.action_type,
        al.entity_type,
        al.entity_id,
        al.ip_address,
        al.user_agent,
        al.created_at
    FROM audit_logs al
    LEFT JOIN users u ON al.user_id = u.user_id
    WHERE al.created_at BETWEEN p_start_date AND p_end_date
    AND (p_user_id IS NULL OR al.user_id = p_user_id)
    AND (p_action_type IS NULL OR al.action_type = p_action_type)
    ORDER BY al.created_at DESC
    LIMIT p_limit
    OFFSET p_offset;
END;
$$;


--
-- Name: get_conversation_key(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_conversation_key(p_conversation_id uuid, p_user_id uuid) RETURNS TABLE(session_key_id uuid, aes_key_encrypted text, aes_key_iv character varying, encrypted_with_key_version integer, created_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        csk.session_key_id,
        csk.aes_key_encrypted,
        csk.aes_key_iv,
        csk.encrypted_with_key_version,
        csk.created_at
    FROM chat_session_keys csk
    WHERE csk.conversation_id = p_conversation_id
    AND csk.encrypted_for_user_id = p_user_id;
END;
$$;


--
-- Name: get_conversation_media(uuid, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_conversation_media(p_conversation_id uuid, p_limit integer DEFAULT 20, p_offset integer DEFAULT 0) RETURNS TABLE(media_id uuid, message_id uuid, file_name character varying, file_type character varying, file_size bigint, mime_type character varying, thumbnail_url text, access_url text, created_at timestamp with time zone, expires_at timestamp with time zone, sender_id uuid, is_anonymous boolean, anonymous_display_gender character varying)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_anonymous_identities_exists BOOLEAN;
BEGIN
    -- Check if anonymous_identities table exists
    SELECT EXISTS (
        SELECT FROM information_schema.tables 
        WHERE table_schema = 'public' 
        AND table_name = 'anonymous_identities'
    ) INTO v_anonymous_identities_exists;
    
    IF v_anonymous_identities_exists THEN
        RETURN QUERY
        SELECT 
            mu.media_id,
            mu.message_id,
            mu.file_name,
            mu.file_type,
            mu.file_size,
            mu.mime_type,
            mu.thumbnail_url,
            mu.access_url,
            mu.created_at,
            mu.expires_at,
            cm.sender_id,
            cm.is_anonymous,
            ai.display_gender
        FROM media_uploads mu
        JOIN chat_messages cm ON mu.message_id = cm.message_id
        LEFT JOIN anonymous_identities ai ON cm.anonymous_identity_id = ai.identity_id
        WHERE mu.conversation_id = p_conversation_id
        AND mu.upload_status = 'completed'
        AND mu.expires_at > NOW()
        ORDER BY mu.created_at DESC
        LIMIT p_limit
        OFFSET p_offset;
    ELSE
        RETURN QUERY
        SELECT 
            mu.media_id,
            mu.message_id,
            mu.file_name,
            mu.file_type,
            mu.file_size,
            mu.mime_type,
            mu.thumbnail_url,
            mu.access_url,
            mu.created_at,
            mu.expires_at,
            cm.sender_id,
            cm.is_anonymous,
            NULL::VARCHAR as display_gender
        FROM media_uploads mu
        JOIN chat_messages cm ON mu.message_id = cm.message_id
        WHERE mu.conversation_id = p_conversation_id
        AND mu.upload_status = 'completed'
        AND mu.expires_at > NOW()
        ORDER BY mu.created_at DESC
        LIMIT p_limit
        OFFSET p_offset;
    END IF;
END;
$$;


--
-- Name: get_conversation_messages(uuid, integer, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_conversation_messages(p_conversation_id uuid, p_limit integer DEFAULT 50, p_before timestamp with time zone DEFAULT NULL::timestamp with time zone) RETURNS TABLE(message_id uuid, sender_id uuid, message_type character varying, encrypted_content text, content_iv character varying, content_auth_tag character varying, media_url text, is_anonymous boolean, anonymous_identity_id uuid, is_edited boolean, parent_message_id uuid, created_at timestamp with time zone, updated_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        cm.message_id,
        cm.sender_id,
        cm.message_type,
        cm.encrypted_content,
        cm.content_iv,
        cm.content_auth_tag,
        cm.media_url,
        cm.is_anonymous,
        cm.anonymous_identity_id,
        cm.is_edited,
        cm.parent_message_id,
        cm.created_at,
        cm.updated_at
    FROM chat_messages cm
    WHERE cm.conversation_id = p_conversation_id
    AND cm.is_deleted = FALSE
    AND (p_before IS NULL OR cm.created_at < p_before)
    ORDER BY cm.created_at DESC
    LIMIT p_limit;
END;
$$;


--
-- Name: get_group_key(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_group_key(p_group_id uuid, p_user_id uuid) RETURNS TABLE(session_key_id uuid, aes_key_encrypted text, aes_key_iv character varying, encrypted_with_key_version integer, created_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        csk.session_key_id,
        csk.aes_key_encrypted,
        csk.aes_key_iv,
        csk.encrypted_with_key_version,
        csk.created_at
    FROM chat_session_keys csk
    WHERE csk.group_id = p_group_id
    AND csk.encrypted_for_user_id = p_user_id;
END;
$$;


--
-- Name: get_group_media(uuid, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_group_media(p_group_id uuid, p_limit integer DEFAULT 20, p_offset integer DEFAULT 0) RETURNS TABLE(media_id uuid, message_id uuid, file_name character varying, file_type character varying, file_size bigint, mime_type character varying, thumbnail_url text, access_url text, created_at timestamp with time zone, expires_at timestamp with time zone, sender_id uuid, is_anonymous boolean, anonymous_display_name character varying, anonymous_display_gender character varying)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_anonymous_identities_exists BOOLEAN;
BEGIN
    -- Check if anonymous_identities table exists
    SELECT EXISTS (
        SELECT FROM information_schema.tables 
        WHERE table_schema = 'public' 
        AND table_name = 'anonymous_identities'
    ) INTO v_anonymous_identities_exists;
    
    IF v_anonymous_identities_exists THEN
        RETURN QUERY
        SELECT 
            mu.media_id,
            mu.message_id,
            mu.file_name,
            mu.file_type,
            mu.file_size,
            mu.mime_type,
            mu.thumbnail_url,
            mu.access_url,
            mu.created_at,
            mu.expires_at,
            cm.sender_id,
            cm.is_anonymous,
            gm.anonymous_display_name,
            ai.display_gender
        FROM media_uploads mu
        JOIN chat_messages cm ON mu.message_id = cm.message_id
        LEFT JOIN anonymous_identities ai ON cm.anonymous_identity_id = ai.identity_id
        LEFT JOIN group_members gm ON cm.sender_id = gm.user_id 
            AND gm.group_id = p_group_id
        WHERE mu.group_id = p_group_id
        AND mu.upload_status = 'completed'
        AND mu.expires_at > NOW()
        ORDER BY mu.created_at DESC
        LIMIT p_limit
        OFFSET p_offset;
    ELSE
        RETURN QUERY
        SELECT 
            mu.media_id,
            mu.message_id,
            mu.file_name,
            mu.file_type,
            mu.file_size,
            mu.mime_type,
            mu.thumbnail_url,
            mu.access_url,
            mu.created_at,
            mu.expires_at,
            cm.sender_id,
            cm.is_anonymous,
            gm.anonymous_display_name,
            NULL::VARCHAR as display_gender
        FROM media_uploads mu
        JOIN chat_messages cm ON mu.message_id = cm.message_id
        LEFT JOIN group_members gm ON cm.sender_id = gm.user_id 
            AND gm.group_id = p_group_id
        WHERE mu.group_id = p_group_id
        AND mu.upload_status = 'completed'
        AND mu.expires_at > NOW()
        ORDER BY mu.created_at DESC
        LIMIT p_limit
        OFFSET p_offset;
    END IF;
END;
$$;


--
-- Name: get_group_member_count(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_group_member_count(p_group_id uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    member_count INTEGER;
    table_exists BOOLEAN;
BEGIN
    -- Check if group_members table exists
    SELECT EXISTS (
        SELECT FROM information_schema.tables 
        WHERE table_schema = 'public' 
        AND table_name = 'group_members'
    ) INTO table_exists;
    
    IF table_exists THEN
        SELECT COUNT(*) INTO member_count
        FROM group_members
        WHERE group_id = p_group_id;
    ELSE
        member_count := 0;
    END IF;
    
    RETURN member_count;
END;
$$;


--
-- Name: get_group_messages(uuid, integer, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_group_messages(p_group_id uuid, p_limit integer DEFAULT 50, p_before timestamp with time zone DEFAULT NULL::timestamp with time zone) RETURNS TABLE(message_id uuid, sender_id uuid, message_type character varying, encrypted_content text, content_iv character varying, content_auth_tag character varying, media_url text, is_anonymous boolean, anonymous_display_name character varying, anonymous_display_gender character varying, is_edited boolean, parent_message_id uuid, created_at timestamp with time zone, updated_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        cm.message_id,
        cm.sender_id,
        cm.message_type,
        cm.encrypted_content,
        cm.content_iv,
        cm.content_auth_tag,
        cm.media_url,
        cm.is_anonymous,
        COALESCE(gm.anonymous_display_name, 'Anonymous') as anonymous_display_name,
        ai.display_gender,
        cm.is_edited,
        cm.parent_message_id,
        cm.created_at,
        cm.updated_at
    FROM chat_messages cm
    LEFT JOIN group_members gm ON cm.sender_id = gm.user_id 
        AND cm.group_id = gm.group_id
    LEFT JOIN anonymous_identities ai ON cm.anonymous_identity_id = ai.identity_id
    WHERE cm.group_id = p_group_id
    AND cm.is_deleted = FALSE
    AND (p_before IS NULL OR cm.created_at < p_before)
    ORDER BY cm.created_at DESC
    LIMIT p_limit;
END;
$$;


--
-- Name: get_message_reaction_counts(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_message_reaction_counts(msg_id uuid) RETURNS TABLE(emoji character varying, count bigint)
    LANGUAGE plpgsql
    AS $$
BEGIN
    RETURN QUERY
    SELECT mr.emoji, COUNT(*)::BIGINT as count
    FROM message_reactions mr
    WHERE mr.message_id = msg_id
    GROUP BY mr.emoji
    ORDER BY count DESC, mr.emoji;
END;
$$;


--
-- Name: get_message_read_status(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_message_read_status(p_message_id uuid) RETURNS TABLE(user_id uuid, status character varying, read_at timestamp with time zone, delivered_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        ms.user_id,
        ms.status,
        ms.read_at,
        ms.delivered_at
    FROM message_status ms
    WHERE ms.message_id = p_message_id
    ORDER BY ms.read_at DESC NULLS LAST;
END;
$$;


--
-- Name: get_next_admin_candidate(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_next_admin_candidate(p_group_id uuid) RETURNS TABLE(member_id uuid, user_id uuid, name character varying, roll_no character varying, joined_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        gm.member_id,
        gm.user_id,
        COALESCE(u.name, 'Unknown') as name,
        COALESCE(u.roll_no, '') as roll_no,
        gm.joined_at
    FROM group_members gm
    LEFT JOIN users u ON gm.user_id = u.user_id
    WHERE gm.group_id = p_group_id
    AND gm.is_admin = FALSE
    AND gm.is_owner = FALSE
    AND NOT is_user_banned(p_group_id, gm.user_id)
    ORDER BY gm.joined_at ASC
    LIMIT 1;
END;
$$;


--
-- Name: get_or_create_conversation(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_or_create_conversation(p_user1_id uuid, p_user2_id uuid) RETURNS TABLE(conversation_id uuid, user1_id uuid, user2_id uuid, is_anonymous boolean, is_accepted boolean, is_blocked boolean, created_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_conversation_id UUID;
    v_user1 UUID;
    v_user2 UUID;
BEGIN
    -- Ensure consistent ordering (smaller ID first)
    IF p_user1_id < p_user2_id THEN
        v_user1 := p_user1_id;
        v_user2 := p_user2_id;
    ELSE
        v_user1 := p_user2_id;
        v_user2 := p_user1_id;
    END IF;

    -- Try to find existing conversation
    SELECT c.conversation_id INTO v_conversation_id
    FROM chat_conversations c
    WHERE c.user1_id = v_user1 
      AND c.user2_id = v_user2
      AND c.is_blocked = false;

    -- If not found, create new
    IF v_conversation_id IS NULL THEN
        INSERT INTO chat_conversations (user1_id, user2_id, created_at)
        VALUES (v_user1, v_user2, NOW())
        RETURNING chat_conversations.conversation_id INTO v_conversation_id;
    END IF;

    -- Return the conversation
    RETURN QUERY
    SELECT 
        c.conversation_id,
        c.user1_id,
        c.user2_id,
        c.is_anonymous,
        c.is_accepted,
        c.is_blocked,
        c.created_at
    FROM chat_conversations c
    WHERE c.conversation_id = v_conversation_id;
END;
$$;


--
-- Name: get_pending_requests(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_pending_requests(p_user_id uuid) RETURNS TABLE(request_id uuid, sender_id uuid, receiver_id uuid, request_type character varying, anonymous_identity_id uuid, anonymous_display_gender character varying, created_at timestamp with time zone, expires_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    anonymous_identities_exists BOOLEAN;
BEGIN
    SELECT EXISTS (SELECT FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'anonymous_identities') INTO anonymous_identities_exists;
    IF anonymous_identities_exists THEN
        RETURN QUERY SELECT cr.request_id, cr.sender_id, cr.receiver_id, cr.request_type, cr.anonymous_identity_id, ai.display_gender, cr.created_at, cr.expires_at FROM chat_requests cr LEFT JOIN anonymous_identities ai ON cr.anonymous_identity_id = ai.identity_id WHERE cr.receiver_id = p_user_id AND cr.status = 'pending' ORDER BY cr.created_at DESC;
    ELSE
        RETURN QUERY SELECT cr.request_id, cr.sender_id, cr.receiver_id, cr.request_type, cr.anonymous_identity_id, NULL::VARCHAR as display_gender, cr.created_at, cr.expires_at FROM chat_requests cr WHERE cr.receiver_id = p_user_id AND cr.status = 'pending' ORDER BY cr.created_at DESC;
    END IF;
END;
$$;


--
-- Name: get_poll_results(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_poll_results(p_poll_id uuid) RETURNS TABLE(vote_id uuid, voter_type character varying, voter_id uuid, voter_name character varying, vote_value boolean, voted_at timestamp with time zone, is_anonymous boolean, anonymous_display_name character varying, anonymous_display_gender character varying)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_anonymous_identities_exists BOOLEAN;
BEGIN
    -- Check if anonymous_identities table exists
    SELECT EXISTS (
        SELECT FROM information_schema.tables 
        WHERE table_schema = 'public' 
        AND table_name = 'anonymous_identities'
    ) INTO v_anonymous_identities_exists;
    
    IF v_anonymous_identities_exists THEN
        RETURN QUERY
        SELECT 
            v.vote_id,
            CASE 
                WHEN v.user_id IS NOT NULL THEN 'user'
                WHEN v.anonymous_identity_id IS NOT NULL THEN 'anonymous'
                ELSE 'unknown'
            END as voter_type,
            COALESCE(v.user_id, ai.user_id) as voter_id,
            u.name as voter_name,
            v.vote_value,
            v.voted_at,
            v.anonymous_identity_id IS NOT NULL as is_anonymous,
            gm.anonymous_display_name,
            ai.display_gender
        FROM votes v
        LEFT JOIN users u ON v.user_id = u.user_id
        LEFT JOIN anonymous_identities ai ON v.anonymous_identity_id = ai.identity_id
        LEFT JOIN group_members gm ON ai.user_id = gm.user_id 
            AND EXISTS (
                SELECT 1 FROM polls p 
                WHERE p.poll_id = v.poll_id 
                AND p.group_id = gm.group_id
            )
        WHERE v.poll_id = p_poll_id
        ORDER BY v.voted_at DESC;
    ELSE
        RETURN QUERY
        SELECT 
            v.vote_id,
            'user' as voter_type,
            v.user_id as voter_id,
            u.name as voter_name,
            v.vote_value,
            v.voted_at,
            FALSE as is_anonymous,
            NULL::VARCHAR as anonymous_display_name,
            NULL::VARCHAR as anonymous_display_gender
        FROM votes v
        JOIN users u ON v.user_id = u.user_id
        WHERE v.poll_id = p_poll_id
        ORDER BY v.voted_at DESC;
    END IF;
END;
$$;


--
-- Name: get_unread_notification_count(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_unread_notification_count(p_user_id uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_count INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_count
    FROM system_notifications 
    WHERE user_id = p_user_id
    AND is_read = FALSE
    AND expires_at > NOW();
    
    RETURN v_count;
END;
$$;


--
-- Name: get_user_media(uuid, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_user_media(p_user_id uuid, p_limit integer DEFAULT 20, p_offset integer DEFAULT 0) RETURNS TABLE(media_id uuid, conversation_id uuid, group_id uuid, file_name character varying, file_type character varying, file_size bigint, mime_type character varying, thumbnail_url text, access_url text, upload_status character varying, created_at timestamp with time zone, expires_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        mu.media_id,
        mu.conversation_id,
        mu.group_id,
        mu.file_name,
        mu.file_type,
        mu.file_size,
        mu.mime_type,
        mu.thumbnail_url,
        mu.access_url,
        mu.upload_status,
        mu.created_at,
        mu.expires_at
    FROM media_uploads mu
    WHERE mu.user_id = p_user_id
    AND mu.upload_status IN ('uploading', 'completed')
    ORDER BY mu.created_at DESC
    LIMIT p_limit
    OFFSET p_offset;
END;
$$;


--
-- Name: get_user_notifications(uuid, boolean, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_user_notifications(p_user_id uuid, p_unread_only boolean DEFAULT false, p_limit integer DEFAULT 20, p_offset integer DEFAULT 0) RETURNS TABLE(notification_id uuid, notification_type character varying, title character varying, body text, data jsonb, is_read boolean, read_at timestamp with time zone, created_at timestamp with time zone, expires_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        sn.notification_id,
        sn.notification_type,
        sn.title,
        sn.body,
        sn.data,
        sn.is_read,
        sn.read_at,
        sn.created_at,
        sn.expires_at
    FROM system_notifications sn
    WHERE sn.user_id = p_user_id
    AND sn.expires_at > NOW()
    AND (NOT p_unread_only OR sn.is_read = FALSE)
    ORDER BY sn.created_at DESC
    LIMIT p_limit
    OFFSET p_offset;
END;
$$;


--
-- Name: get_user_public_key(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_user_public_key(p_user_id uuid) RETURNS TABLE(user_id uuid, public_key text, key_version integer, created_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        uek.user_id,
        uek.public_key,
        uek.key_version,
        uek.created_at
    FROM user_encryption_keys uek
    WHERE uek.user_id = p_user_id;
END;
$$;


--
-- Name: get_user_reports(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_user_reports(p_user_id uuid) RETURNS TABLE(report_id uuid, report_type character varying, description text, status character varying, created_at timestamp with time zone, resolved_at timestamp with time zone, reported_user_name character varying, reported_group_name character varying, reported_message_preview text)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        r.report_id,
        r.report_type,
        r.description,
        r.status,
        r.created_at,
        r.resolved_at,
        u.name as reported_user_name,
        g.group_name as reported_group_name,
        LEFT(cm.encrypted_content, 100) as reported_message_preview
    FROM reports r
    LEFT JOIN users u ON r.reported_user_id = u.user_id
    LEFT JOIN groups g ON r.reported_group_id = g.group_id
    LEFT JOIN chat_messages cm ON r.reported_message_id = cm.message_id
    WHERE r.reporter_user_id = p_user_id
    ORDER BY r.created_at DESC;
END;
$$;


--
-- Name: get_users_public_keys(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_users_public_keys(p_user_ids uuid[]) RETURNS TABLE(user_id uuid, public_key text, key_version integer)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        uek.user_id,
        uek.public_key,
        uek.key_version
    FROM user_encryption_keys uek
    WHERE uek.user_id = ANY(p_user_ids);
END;
$$;


--
-- Name: has_chat_key(uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.has_chat_key(p_user_id uuid, p_conversation_id uuid DEFAULT NULL::uuid, p_group_id uuid DEFAULT NULL::uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_has_key BOOLEAN;
BEGIN
    IF p_conversation_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM chat_session_keys 
            WHERE conversation_id = p_conversation_id
            AND encrypted_for_user_id = p_user_id
        ) INTO v_has_key;
    ELSIF p_group_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM chat_session_keys 
            WHERE group_id = p_group_id
            AND encrypted_for_user_id = p_user_id
        ) INTO v_has_key;
    ELSE
        v_has_key := FALSE;
    END IF;
    
    RETURN v_has_key;
END;
$$;


--
-- Name: has_user_reacted(uuid, uuid, character varying); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.has_user_reacted(msg_id uuid, usr_id uuid, reaction_emoji character varying) RETURNS boolean
    LANGUAGE plpgsql
    AS $$
BEGIN
    RETURN EXISTS (
        SELECT 1 FROM message_reactions
        WHERE message_id = msg_id 
        AND user_id = usr_id 
        AND emoji = reaction_emoji
    );
END;
$$;


--
-- Name: is_group_member(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_group_member(p_group_id uuid, p_user_id uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    is_member BOOLEAN;
    table_exists BOOLEAN;
BEGIN
    -- Check if group_members table exists
    SELECT EXISTS (
        SELECT FROM information_schema.tables 
        WHERE table_schema = 'public' 
        AND table_name = 'group_members'
    ) INTO table_exists;
    
    IF table_exists THEN
        SELECT EXISTS (
            SELECT 1 FROM group_members 
            WHERE group_id = p_group_id AND user_id = p_user_id
        ) INTO is_member;
    ELSE
        is_member := false;
    END IF;
    
    RETURN is_member;
END;
$$;


--
-- Name: is_user_banned(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_user_banned(p_group_id uuid, p_user_id uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    is_banned BOOLEAN;
BEGIN
    SELECT EXISTS (
        SELECT 1 FROM group_bans 
        WHERE group_id = p_group_id 
        AND user_id = p_user_id
        AND (expires_at IS NULL OR expires_at > NOW())
    ) INTO is_banned;
    
    RETURN is_banned;
END;
$$;


--
-- Name: is_user_blocked(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_user_blocked(p_blocker_id uuid, p_blocked_id uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_is_blocked BOOLEAN;
BEGIN
    SELECT EXISTS (
        SELECT 1 FROM user_blocks 
        WHERE blocker_id = p_blocker_id 
        AND blocked_id = p_blocked_id
        AND (
            block_type = 'permanent' 
            OR (block_type = 'temporary' AND expires_at > NOW())
        )
    ) INTO v_is_blocked;
    
    RETURN v_is_blocked;
END;
$$;


--
-- Name: log_audit_event(uuid, character varying, character varying, uuid, jsonb, jsonb, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.log_audit_event(p_user_id uuid, p_action_type character varying, p_entity_type character varying DEFAULT NULL::character varying, p_entity_id uuid DEFAULT NULL::uuid, p_old_values jsonb DEFAULT NULL::jsonb, p_new_values jsonb DEFAULT NULL::jsonb, p_ip_address inet DEFAULT NULL::inet, p_user_agent text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_log_id UUID;
BEGIN
    INSERT INTO audit_logs (
        user_id,
        action_type,
        entity_type,
        entity_id,
        old_values,
        new_values,
        ip_address,
        user_agent
    ) VALUES (
        p_user_id,
        p_action_type,
        p_entity_type,
        p_entity_id,
        p_old_values,
        p_new_values,
        p_ip_address,
        p_user_agent
    )
    RETURNING log_id INTO v_log_id;
    
    RETURN v_log_id;
END;
$$;


--
-- Name: log_user_action(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.log_user_action() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    INSERT INTO audit_logs (
        user_id,
        action_type,
        entity_type,
        entity_id,
        old_values,
        new_values
    ) VALUES (
        CASE 
            WHEN TG_OP = 'DELETE' THEN OLD.user_id
            ELSE COALESCE(NEW.user_id, OLD.user_id)
        END,
        TG_OP,
        TG_TABLE_NAME,
        CASE 
            WHEN TG_OP = 'DELETE' THEN OLD.user_id
            ELSE COALESCE(NEW.user_id, OLD.user_id)
        END,
        CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) ELSE NULL END,
        CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) ELSE NULL END
    );
    
    RETURN NULL;
END;
$$;


--
-- Name: manage_poll_lifecycle(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.manage_poll_lifecycle() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- Prevent updates on expired polls unless status is being resolved
    IF OLD.status = 'active'
       AND OLD.expires_at <= NOW()
       AND NEW.status = 'active'
    THEN
        RETURN OLD;
    END IF;

    RETURN NEW;
END;
$$;


--
-- Name: mark_all_notifications_as_read(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_all_notifications_as_read(p_user_id uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_updated_count INTEGER;
BEGIN
    WITH updated AS (
        UPDATE system_notifications 
        SET is_read = TRUE,
            read_at = NOW()
        WHERE user_id = p_user_id
        AND is_read = FALSE
        AND expires_at > NOW()
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_updated_count FROM updated;
    
    RETURN v_updated_count;
END;
$$;


--
-- Name: mark_message_as_delivered(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_message_as_delivered(p_message_id uuid, p_user_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    UPDATE message_status 
    SET status = 'delivered',
        delivered_at = NOW()
    WHERE message_id = p_message_id 
    AND user_id = p_user_id
    AND status = 'sent';
END;
$$;


--
-- Name: mark_message_as_read(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_message_as_read(p_message_id uuid, p_user_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    UPDATE message_status 
    SET status = 'read',
        read_at = NOW()
    WHERE message_id = p_message_id 
    AND user_id = p_user_id
    AND status != 'read';
END;
$$;


--
-- Name: mark_notification_as_read(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_notification_as_read(p_notification_id uuid, p_user_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    UPDATE system_notifications 
    SET is_read = TRUE,
        read_at = NOW()
    WHERE notification_id = p_notification_id
    AND user_id = p_user_id
    AND is_read = FALSE;
END;
$$;


--
-- Name: promote_random_admin_on_empty(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.promote_random_admin_on_empty() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    random_member RECORD;
    target_group_id UUID;
BEGIN

    -- Get the group_id from OLD (for DELETE) or NEW (for UPDATE)
    target_group_id := COALESCE(OLD.group_id, NEW.group_id);

    -- Check if no admins left after deletion/update
    IF NOT EXISTS (
        SELECT 1 FROM group_members 
        WHERE group_id = target_group_id 
        AND (is_admin = TRUE OR is_owner = TRUE)
    ) THEN
        -- Find a random non-banned member to promote
        SELECT * INTO random_member
        FROM group_members gm
        WHERE gm.group_id = target_group_id
        AND NOT EXISTS (
            SELECT 1 FROM group_bans gb
            WHERE gb.group_id = gm.group_id
            AND gb.user_id = gm.user_id
            AND (gb.expires_at IS NULL OR gb.expires_at > NOW())
        )
        ORDER BY joined_at ASC -- Promote oldest member first
        LIMIT 1;
        
        IF FOUND THEN
            -- Promote to admin
            UPDATE group_members 
            SET is_admin = TRUE,
                can_add_members = TRUE,
                can_remove_members = TRUE,
                can_edit_group = TRUE
            WHERE member_id = random_member.member_id;
        END IF;
    END IF;
    
    RETURN COALESCE(NEW, OLD);
END;
$$;


--
-- Name: resolve_report(uuid, uuid, character varying, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.resolve_report(p_report_id uuid, p_resolved_by uuid, p_status character varying, p_resolution_notes text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- Validate status
    IF p_status NOT IN ('resolved', 'dismissed') THEN
        RAISE EXCEPTION 'Invalid resolution status';
    END IF;
    
    -- Update report
    UPDATE reports 
    SET status = p_status,
        resolved_by = p_resolved_by,
        resolution_notes = p_resolution_notes,
        resolved_at = NOW()
    WHERE report_id = p_report_id
    AND status IN ('pending', 'reviewing');
    
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Report not found or already resolved';
    END IF;
    
    -- Notify reporter
    INSERT INTO system_notifications (
        user_id,
        notification_type,
        title,
        body,
        data
    )
    SELECT 
        r.reporter_user_id,
        'system_alert',
        'Report ' || p_status,
        'Your report has been ' || p_status || '. ' || COALESCE(p_resolution_notes, ''),
        jsonb_build_object(
            'report_id', p_report_id,
            'resolution_status', p_status,
            'resolved_by', p_resolved_by,
            'resolved_at', NOW()
        )
    FROM reports r
    WHERE r.report_id = p_report_id;
END;
$$;


--
-- Name: rotate_group_keys(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rotate_group_keys(p_group_id uuid, p_new_keys_data jsonb) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_old_version INTEGER;
BEGIN
    -- Get current max key version
    SELECT COALESCE(MAX(encrypted_with_key_version), 0) INTO v_old_version
    FROM chat_session_keys 
    WHERE group_id = p_group_id;
    
    -- Delete old keys
    DELETE FROM chat_session_keys 
    WHERE group_id = p_group_id;
    
    -- Insert new keys with incremented version
    PERFORM set_group_keys(
        p_group_id,
        jsonb_set(
            p_new_keys_data,
            '{0,version}',
            to_jsonb(v_old_version + 1)
        )
    );
    
    -- Update messages to use new key version
    UPDATE chat_messages 
    SET encryption_key_version = v_old_version + 1
    WHERE group_id = p_group_id;
    
    RETURN v_old_version + 1;
END;
$$;


--
-- Name: send_chat_request(uuid, uuid, character varying, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.send_chat_request(p_sender_id uuid, p_receiver_id uuid, p_request_type character varying DEFAULT 'normal'::character varying, p_anonymous_identity_id uuid DEFAULT NULL::uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_request_id UUID;
    v_blocked BOOLEAN;
    user_blocks_exists BOOLEAN;
    system_notifications_exists BOOLEAN;
BEGIN
    SELECT EXISTS (SELECT FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'user_blocks') INTO user_blocks_exists;
    IF user_blocks_exists THEN
        SELECT EXISTS (SELECT 1 FROM user_blocks WHERE (blocker_id = p_receiver_id AND blocked_id = p_sender_id) OR (blocker_id = p_sender_id AND blocked_id = p_receiver_id)) INTO v_blocked;
        IF v_blocked THEN RAISE EXCEPTION 'Cannot send request: user is blocked'; END IF;
    END IF;
    
    IF EXISTS (SELECT FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'chat_conversations') AND EXISTS (SELECT 1 FROM chat_conversations WHERE (user1_id = LEAST(p_sender_id, p_receiver_id) AND user2_id = GREATEST(p_sender_id, p_receiver_id)) AND is_accepted = TRUE) THEN
        RAISE EXCEPTION 'Already have an active conversation';
    END IF;
    
    INSERT INTO chat_requests (sender_id, receiver_id, request_type, anonymous_identity_id, status, expires_at)
    VALUES (p_sender_id, p_receiver_id, p_request_type, p_anonymous_identity_id, 'pending', NOW() + INTERVAL '24 hours')
    ON CONFLICT (sender_id, receiver_id, request_type) WHERE status = 'pending'
    DO UPDATE SET anonymous_identity_id = EXCLUDED.anonymous_identity_id, expires_at = EXCLUDED.expires_at, updated_at = NOW()
    RETURNING request_id INTO v_request_id;
    
    SELECT EXISTS (SELECT FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'system_notifications') INTO system_notifications_exists;
    IF system_notifications_exists THEN
        INSERT INTO system_notifications (user_id, notification_type, title, body, data)
        VALUES (p_receiver_id, 'chat_request', CASE WHEN p_request_type = 'anonymous' THEN 'Anonymous chat request' ELSE 'New chat request' END, CASE WHEN p_request_type = 'anonymous' THEN 'You have received an anonymous chat request' ELSE 'You have received a chat request' END, jsonb_build_object('request_id', v_request_id,'sender_id', p_sender_id,'request_type', p_request_type,'received_at', NOW()));
    END IF;
    RETURN v_request_id;
END;
$$;


--
-- Name: set_conversation_keys(uuid, uuid, text, character varying, uuid, text, character varying, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_conversation_keys(p_conversation_id uuid, p_user1_id uuid, p_user1_key_encrypted text, p_user1_key_iv character varying, p_user2_id uuid, p_user2_key_encrypted text, p_user2_key_iv character varying, p_key_version integer DEFAULT 1) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- Delete any existing keys for this conversation
    DELETE FROM chat_session_keys 
    WHERE conversation_id = p_conversation_id;
    
    -- Insert keys for both users
    INSERT INTO chat_session_keys (
        conversation_id,
        aes_key_encrypted,
        aes_key_iv,
        encrypted_for_user_id,
        encrypted_with_key_version
    ) VALUES 
    (
        p_conversation_id,
        p_user1_key_encrypted,
        p_user1_key_iv,
        p_user1_id,
        p_key_version
    ),
    (
        p_conversation_id,
        p_user2_key_encrypted,
        p_user2_key_iv,
        p_user2_id,
        p_key_version
    );
END;
$$;


--
-- Name: set_group_keys(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_group_keys(p_group_id uuid, p_keys_data jsonb) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_key_record JSONB;
    v_keys_set INTEGER := 0;
BEGIN
    -- Delete any existing keys for this group
    DELETE FROM chat_session_keys 
    WHERE group_id = p_group_id;
    
    -- Insert new keys for all members
    FOR v_key_record IN SELECT * FROM jsonb_array_elements(p_keys_data)
    LOOP
        INSERT INTO chat_session_keys (
            group_id,
            aes_key_encrypted,
            aes_key_iv,
            encrypted_for_user_id,
            encrypted_with_key_version
        ) VALUES (
            p_group_id,
            v_key_record->>'encrypted_key',
            v_key_record->>'key_iv',
            (v_key_record->>'user_id')::UUID,
            1
        );
        
        v_keys_set := v_keys_set + 1;
    END LOOP;
    
    RETURN v_keys_set;
END;
$$;


--
-- Name: set_user_public_key(uuid, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_user_public_key(p_user_id uuid, p_public_key text, p_key_version integer DEFAULT 1) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_key_id UUID;
BEGIN
    INSERT INTO user_encryption_keys (
        user_id,
        public_key,
        key_version
    ) VALUES (
        p_user_id,
        p_public_key,
        p_key_version
    )
    ON CONFLICT (user_id) 
    DO UPDATE SET 
        public_key = EXCLUDED.public_key,
        key_version = EXCLUDED.key_version + 1,
        updated_at = NOW()
    RETURNING user_encrypt_id INTO v_key_id;
    
    RETURN v_key_id;
END;
$$;


--
-- Name: unblock_expired_users(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.unblock_expired_users() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- Delete expired temporary blocks
    DELETE FROM user_blocks 
    WHERE block_type = 'temporary'
    AND expires_at <= NOW();
    
    RETURN NEW;
END;
$$;


--
-- Name: unblock_user(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.unblock_user(p_blocker_id uuid, p_blocked_id uuid) RETURNS TABLE(success boolean, can_message_now boolean, remaining_blocker_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_deleted_count INTEGER;
    v_remaining_blocks INTEGER;
    v_remaining_blocker_id UUID;
BEGIN
    -- Delete the block
    DELETE FROM user_blocks 
    WHERE blocker_id = p_blocker_id 
    AND blocked_id = p_blocked_id;
    
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    
    IF v_deleted_count = 0 THEN
        RAISE EXCEPTION 'Block not found';
    END IF;
    
    -- Check if ANY blocks remain between these two users (in either direction)
    SELECT COUNT(*), MAX(blocker_id)
    INTO v_remaining_blocks, v_remaining_blocker_id
    FROM user_blocks 
    WHERE (blocker_id = p_blocker_id AND blocked_id = p_blocked_id)
       OR (blocker_id = p_blocked_id AND blocked_id = p_blocker_id);
    
    IF v_remaining_blocks = 0 THEN
        -- No blocks remain - fully unblock the conversation
        UPDATE chat_conversations 
        SET is_blocked = FALSE, 
            blocked_by_user_id = NULL,
            updated_at = NOW()
        WHERE (user1_id = p_blocker_id AND user2_id = p_blocked_id) 
           OR (user1_id = p_blocked_id AND user2_id = p_blocker_id)
           OR (user1_id = LEAST(p_blocker_id, p_blocked_id) AND user2_id = GREATEST(p_blocker_id, p_blocked_id));
        
        RETURN QUERY SELECT TRUE, TRUE, NULL::UUID;
    ELSE
        -- Blocks still exist - update who is blocking
        UPDATE chat_conversations 
        SET is_blocked = TRUE,
            blocked_by_user_id = v_remaining_blocker_id,
            updated_at = NOW()
        WHERE (user1_id = p_blocker_id AND user2_id = p_blocked_id) 
           OR (user1_id = p_blocked_id AND user2_id = p_blocker_id)
           OR (user1_id = LEAST(p_blocker_id, p_blocked_id) AND user2_id = GREATEST(p_blocker_id, p_blocked_id));
        
        RETURN QUERY SELECT TRUE, FALSE, v_remaining_blocker_id;
    END IF;
END;
$$;


--
-- Name: update_conversation_last_message(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_conversation_last_message() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.conversation_id IS NOT NULL THEN
        UPDATE chat_conversations 
        SET last_message_at = NEW.created_at,
            updated_at = NOW()
        WHERE conversation_id = NEW.conversation_id;
    END IF;
    
    RETURN NEW;
END;
$$;


--
-- Name: update_delivery_status(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_delivery_status() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- When status changes to 'delivered', set delivered_at
    IF NEW.status = 'delivered' AND OLD.status != 'delivered' THEN
        NEW.delivered_at := NOW();
    END IF;
    
    -- When status changes to 'read', set read_at
    IF NEW.status = 'read' AND OLD.status != 'read' THEN
        NEW.read_at := NOW();
    END IF;
    
    RETURN NEW;
END;
$$;


--
-- Name: update_group_last_activity(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_group_last_activity() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.group_id IS NOT NULL THEN
        UPDATE groups 
        SET updated_at = NOW()
        WHERE group_id = NEW.group_id;
    END IF;
    
    RETURN NEW;
END;
$$;


--
-- Name: update_member_permissions(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_member_permissions() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- If admin or owner, grant full permissions
    IF NEW.is_admin = TRUE OR NEW.is_owner = TRUE THEN
        NEW.can_add_members := TRUE;
        NEW.can_remove_members := TRUE;
        NEW.can_edit_group := TRUE;
    ELSE
        -- Non-admins have limited permissions
        NEW.can_add_members := FALSE;
        NEW.can_remove_members := FALSE;
        NEW.can_edit_group := FALSE;
    END IF;
    
    RETURN NEW;
END;
$$;


--
-- Name: update_message_edited_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_message_edited_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.is_edited = TRUE AND OLD.is_edited = FALSE THEN
        NEW.edited_at = NOW();
    END IF;
    RETURN NEW;
END;
$$;


--
-- Name: update_updated_at_column(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_updated_at_column() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;


--
-- Name: validate_chat_session_key(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.validate_chat_session_key() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_is_member BOOLEAN;
    v_is_participant BOOLEAN;
BEGIN
    -- For conversation keys
    IF NEW.conversation_id IS NOT NULL THEN
        -- Check if user is part of conversation
        SELECT EXISTS (
            SELECT 1 FROM chat_conversations 
            WHERE conversation_id = NEW.conversation_id
            AND (user1_id = NEW.encrypted_for_user_id OR user2_id = NEW.encrypted_for_user_id)
        ) INTO v_is_participant;
        
        IF NOT v_is_participant THEN
            RAISE EXCEPTION 'User is not part of this conversation';
        END IF;
    
    -- For group keys
    ELSIF NEW.group_id IS NOT NULL THEN
        -- Check if user is group member
        SELECT EXISTS (
            SELECT 1 FROM group_members 
            WHERE group_id = NEW.group_id
            AND user_id = NEW.encrypted_for_user_id
        ) INTO v_is_member;
        
        IF NOT v_is_member THEN
            RAISE EXCEPTION 'User is not a member of this group';
        END IF;
    END IF;
    
    RETURN NEW;
END;
$$;


--
-- Name: validate_file_size(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.validate_file_size() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- Max 5MB (5 * 1024 * 1024 = 5242880 bytes)
    IF NEW.file_size > 5242880 THEN
        RAISE EXCEPTION 'File size exceeds 5MB limit';
    END IF;
    
    RETURN NEW;
END;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: group_bans; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_bans (
    ban_id uuid DEFAULT gen_random_uuid() NOT NULL,
    group_id uuid NOT NULL,
    user_id uuid NOT NULL,
    banned_by uuid NOT NULL,
    reason text,
    expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: active_group_bans; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.active_group_bans AS
 SELECT ban_id,
    group_id,
    user_id,
    banned_by,
    reason,
    expires_at,
    created_at,
    ((expires_at IS NULL) OR (expires_at > now())) AS is_active
   FROM public.group_bans;


--
-- Name: anonymous_identities; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.anonymous_identities (
    identity_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    target_user_id uuid,
    conversation_id uuid,
    group_id uuid,
    random_string character varying(50) NOT NULL,
    display_gender character varying(10) NOT NULL,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    last_used_at timestamp with time zone DEFAULT now(),
    is_revealed boolean DEFAULT false,
    revealed_at timestamp with time zone,
    receiver_custom_name character varying(100),
    CONSTRAINT anonymous_identities_display_gender_check CHECK (((display_gender)::text = ANY ((ARRAY['male'::character varying, 'female'::character varying, 'other'::character varying])::text[]))),
    CONSTRAINT chk_anon_target CHECK ((((target_user_id IS NOT NULL) AND (group_id IS NULL)) OR ((target_user_id IS NULL) AND (group_id IS NOT NULL))))
);


--
-- Name: TABLE anonymous_identities; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.anonymous_identities IS 'For anonymous ids to all users';


--
-- Name: COLUMN anonymous_identities.receiver_custom_name; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.anonymous_identities.receiver_custom_name IS 'Custom name set by the receiver (target_user_id) to identify this anonymous sender. NULL means use default random_string.';


--
-- Name: audit_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_logs (
    log_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    action_type character varying(50) NOT NULL,
    entity_type character varying(50),
    entity_id uuid,
    old_values jsonb,
    new_values jsonb,
    ip_address inet,
    user_agent text,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: TABLE audit_logs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.audit_logs IS 'Store the data related to login, signup and so [Perfect and Complete]';


--
-- Name: chat_conversations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.chat_conversations (
    conversation_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user1_id uuid NOT NULL,
    user2_id uuid NOT NULL,
    is_anonymous boolean DEFAULT false,
    anonymous_initiator_id uuid,
    is_accepted boolean DEFAULT false,
    is_blocked boolean DEFAULT false,
    blocked_by_user_id uuid,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    last_message_at timestamp with time zone DEFAULT now()
);


--
-- Name: chat_messages; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.chat_messages (
    message_id uuid DEFAULT gen_random_uuid() NOT NULL,
    conversation_id uuid,
    group_id uuid,
    sender_id uuid NOT NULL,
    message_type character varying(20) DEFAULT 'text'::character varying,
    encrypted_content text NOT NULL,
    content_iv character varying(50) NOT NULL,
    content_auth_tag character varying(50) NOT NULL,
    media_url text,
    media_size integer,
    media_mime_type character varying(100),
    thumbnail_url text,
    is_anonymous boolean DEFAULT false,
    anonymous_identity_id uuid,
    is_edited boolean DEFAULT false,
    is_deleted boolean DEFAULT false,
    deleted_at timestamp with time zone,
    parent_message_id uuid,
    encryption_key_version integer DEFAULT 1,
    key_id uuid,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    was_anonymous_message boolean DEFAULT false,
    deleted_for_everyone boolean DEFAULT false,
    edited_at timestamp with time zone,
    deleted_for_user_ids uuid[] DEFAULT '{}'::uuid[],
    CONSTRAINT chat_messages_message_type_check CHECK (((message_type)::text = ANY ((ARRAY['text'::character varying, 'image'::character varying, 'emoji'::character varying])::text[]))),
    CONSTRAINT chk_conversation_or_group CHECK ((((conversation_id IS NOT NULL) AND (group_id IS NULL)) OR ((conversation_id IS NULL) AND (group_id IS NOT NULL))))
);


--
-- Name: COLUMN chat_messages.is_deleted; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.chat_messages.is_deleted IS 'Message deleted for self (soft delete)';


--
-- Name: COLUMN chat_messages.deleted_for_everyone; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.chat_messages.deleted_for_everyone IS 'Message deleted for everyone (hard delete)';


--
-- Name: COLUMN chat_messages.edited_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.chat_messages.edited_at IS 'Last edit timestamp';


--
-- Name: chat_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.chat_requests (
    request_id uuid DEFAULT gen_random_uuid() NOT NULL,
    sender_id uuid NOT NULL,
    receiver_id uuid NOT NULL,
    request_type character varying(20) DEFAULT 'normal'::character varying,
    anonymous_identity_id uuid,
    status character varying(20) DEFAULT 'pending'::character varying,
    expires_at timestamp with time zone DEFAULT (now() + '24:00:00'::interval),
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CONSTRAINT chat_requests_request_type_check CHECK (((request_type)::text = ANY ((ARRAY['normal'::character varying, 'anonymous'::character varying])::text[]))),
    CONSTRAINT chat_requests_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'accepted'::character varying, 'rejected'::character varying, 'blocked'::character varying, 'expired'::character varying])::text[])))
);


--
-- Name: TABLE chat_requests; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.chat_requests IS 'Tables to create and initiate chats [not to be touched]';


--
-- Name: chat_session_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.chat_session_keys (
    session_key_id uuid DEFAULT gen_random_uuid() NOT NULL,
    conversation_id uuid,
    group_id uuid,
    aes_key_encrypted text NOT NULL,
    aes_key_iv character varying(50),
    encrypted_for_user_id uuid NOT NULL,
    encrypted_with_key_version integer DEFAULT 1,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    CONSTRAINT chk_chat_or_group CHECK ((((conversation_id IS NOT NULL) AND (group_id IS NULL)) OR ((conversation_id IS NULL) AND (group_id IS NOT NULL))))
);


--
-- Name: group_invites; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_invites (
    invite_id uuid DEFAULT gen_random_uuid() NOT NULL,
    group_id uuid NOT NULL,
    invited_by uuid NOT NULL,
    invitee_id uuid NOT NULL,
    invite_token character varying(255),
    invite_type character varying(20) DEFAULT 'private'::character varying,
    status character varying(20) DEFAULT 'pending'::character varying,
    expires_at timestamp with time zone DEFAULT (now() + '30 days'::interval),
    created_at timestamp with time zone DEFAULT now(),
    CONSTRAINT group_invites_invite_type_check CHECK (((invite_type)::text = ANY ((ARRAY['private'::character varying, 'public_link'::character varying])::text[]))),
    CONSTRAINT group_invites_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'accepted'::character varying, 'rejected'::character varying, 'expired'::character varying])::text[])))
);


--
-- Name: group_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_members (
    member_id uuid DEFAULT gen_random_uuid() NOT NULL,
    group_id uuid NOT NULL,
    user_id uuid NOT NULL,
    is_admin boolean DEFAULT false,
    is_owner boolean DEFAULT false,
    is_anonymous boolean DEFAULT false,
    anonymous_display_name character varying(50),
    anonymous_identity_id uuid,
    can_send_messages boolean DEFAULT true,
    can_add_members boolean DEFAULT false,
    can_remove_members boolean DEFAULT false,
    can_edit_group boolean DEFAULT false,
    joined_at timestamp with time zone DEFAULT now(),
    last_seen_at timestamp with time zone DEFAULT now()
);


--
-- Name: group_session_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_session_keys (
    key_id uuid DEFAULT gen_random_uuid() NOT NULL,
    group_id uuid NOT NULL,
    user_id uuid NOT NULL,
    aes_key_encrypted text NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: groups; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.groups (
    group_id uuid DEFAULT gen_random_uuid() NOT NULL,
    group_name character varying(100) NOT NULL,
    group_desc text,
    group_dp_url text,
    is_public boolean DEFAULT true,
    is_active boolean DEFAULT true,
    max_members integer DEFAULT 500,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    master_key text
);


--
-- Name: groups_with_member_count; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.groups_with_member_count AS
 SELECT group_id,
    group_name,
    group_desc,
    group_dp_url,
    is_public,
    is_active,
    max_members,
    created_by,
    created_at,
    updated_at,
    ( SELECT count(*) AS count
           FROM public.group_members gm
          WHERE (gm.group_id = g.group_id)) AS member_count
   FROM public.groups g;


--
-- Name: media_uploads; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.media_uploads (
    media_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    conversation_id uuid,
    group_id uuid,
    message_id uuid,
    file_name character varying(255) NOT NULL,
    file_type character varying(100) NOT NULL,
    file_size bigint NOT NULL,
    mime_type character varying(100),
    storage_path text NOT NULL,
    storage_bucket character varying(100) DEFAULT 'chat-media'::character varying,
    file_key_encrypted text,
    file_key_iv character varying(50),
    access_url text,
    thumbnail_url text,
    expires_at timestamp with time zone,
    upload_status character varying(20) DEFAULT 'uploading'::character varying,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CONSTRAINT chk_media_context CHECK ((((conversation_id IS NOT NULL) AND (group_id IS NULL)) OR ((conversation_id IS NULL) AND (group_id IS NOT NULL)) OR ((conversation_id IS NULL) AND (group_id IS NULL)))),
    CONSTRAINT chk_message_required CHECK ((((conversation_id IS NULL) AND (group_id IS NULL)) OR (message_id IS NOT NULL))),
    CONSTRAINT media_uploads_upload_status_check CHECK (((upload_status)::text = ANY ((ARRAY['uploading'::character varying, 'completed'::character varying, 'failed'::character varying, 'deleted'::character varying])::text[])))
);


--
-- Name: message_edit_history; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.message_edit_history (
    edit_id uuid DEFAULT gen_random_uuid() NOT NULL,
    message_id uuid NOT NULL,
    previous_encrypted_content text NOT NULL,
    previous_content_iv character varying(50) NOT NULL,
    previous_content_auth_tag character varying(50) NOT NULL,
    previous_media_url text,
    edited_at timestamp with time zone DEFAULT now()
);


--
-- Name: TABLE message_edit_history; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.message_edit_history IS 'Msg Edit history [Perfect and Complete Table]';


--
-- Name: message_reactions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.message_reactions (
    reaction_id uuid DEFAULT gen_random_uuid() NOT NULL,
    message_id uuid NOT NULL,
    user_id uuid NOT NULL,
    emoji character varying(10) NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: TABLE message_reactions; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.message_reactions IS 'Msg Reaction table [Complete and Perfect table]';


--
-- Name: message_status; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.message_status (
    status_id uuid DEFAULT gen_random_uuid() NOT NULL,
    message_id uuid NOT NULL,
    user_id uuid NOT NULL,
    status character varying(20) DEFAULT 'sent'::character varying,
    read_at timestamp with time zone,
    delivered_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    CONSTRAINT message_status_status_check CHECK (((status)::text = ANY ((ARRAY['sent'::character varying, 'delivered'::character varying, 'read'::character varying])::text[])))
);


--
-- Name: poll_options; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.poll_options (
    option_id uuid DEFAULT gen_random_uuid() NOT NULL,
    poll_id uuid NOT NULL,
    option_text text NOT NULL,
    option_order integer
);


--
-- Name: polls; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.polls (
    poll_id uuid DEFAULT gen_random_uuid() NOT NULL,
    group_id uuid NOT NULL,
    created_by uuid NOT NULL,
    target_user_id uuid,
    poll_type character varying(20) NOT NULL,
    title character varying(200) NOT NULL,
    description text,
    votes_for integer DEFAULT 0,
    votes_against integer DEFAULT 0,
    total_voters integer DEFAULT 0,
    status character varying(20) DEFAULT 'active'::character varying,
    is_executed boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    expires_at timestamp with time zone NOT NULL,
    executed_at timestamp with time zone,
    parent_poll_id uuid,
    objection_reason text,
    cancellation_reason text,
    cancelled_by uuid,
    CONSTRAINT polls_poll_type_check CHECK (((poll_type)::text = ANY ((ARRAY['kick_member'::character varying, 'make_admin'::character varying, 'remove_admin'::character varying, 'General'::character varying])::text[]))),
    CONSTRAINT polls_status_check CHECK (((status)::text = ANY ((ARRAY['active'::character varying, 'passed'::character varying, 'failed'::character varying, 'cancelled'::character varying, 'expired'::character varying])::text[])))
);


--
-- Name: reports; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reports (
    report_id uuid DEFAULT gen_random_uuid() NOT NULL,
    reporter_user_id uuid NOT NULL,
    reported_user_id uuid,
    reported_group_id uuid,
    reported_message_id uuid,
    report_type character varying(50) NOT NULL,
    description text NOT NULL,
    evidence_urls text[] DEFAULT '{}'::text[],
    status character varying(20) DEFAULT 'pending'::character varying,
    resolved_by uuid,
    resolution_notes text,
    created_at timestamp with time zone DEFAULT now(),
    resolved_at timestamp with time zone,
    CONSTRAINT reports_report_type_check CHECK (((report_type)::text = ANY ((ARRAY['spam'::character varying, 'harassment'::character varying, 'inappropriate_content'::character varying, 'impersonating'::character varying, 'fake_profile'::character varying, 'other'::character varying])::text[]))),
    CONSTRAINT reports_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'reviewing'::character varying, 'resolved'::character varying, 'dismissed'::character varying])::text[])))
);


--
-- Name: system_notifications; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.system_notifications (
    notification_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    notification_type character varying(50) NOT NULL,
    title character varying(200) NOT NULL,
    body text NOT NULL,
    data jsonb,
    is_read boolean DEFAULT false,
    read_at timestamp with time zone,
    expires_at timestamp with time zone DEFAULT (now() + '30 days'::interval),
    created_at timestamp with time zone DEFAULT now(),
    CONSTRAINT system_notifications_notification_type_check CHECK (((notification_type)::text = ANY ((ARRAY['chat_request'::character varying, 'group_invite'::character varying, 'poll_created'::character varying, 'vote_result'::character varying, 'message'::character varying, 'system_alert'::character varying])::text[])))
);


--
-- Name: user_blocks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_blocks (
    block_id uuid DEFAULT gen_random_uuid() NOT NULL,
    blocker_id uuid NOT NULL,
    blocked_id uuid NOT NULL,
    block_type character varying(20) DEFAULT 'permanent'::character varying,
    expires_at timestamp with time zone,
    reason text,
    created_at timestamp with time zone DEFAULT now(),
    CONSTRAINT user_blocks_block_type_check CHECK (((block_type)::text = ANY ((ARRAY['permanent'::character varying, 'temporary'::character varying])::text[])))
);


--
-- Name: user_encryption_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_encryption_keys (
    user_encrypt_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    public_key text NOT NULL,
    key_version integer DEFAULT 1,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    encrypted_private_key text
);


--
-- Name: TABLE user_encryption_keys; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.user_encryption_keys IS 'Store user public key and encrypted private key [all filled, no stuff remain]';


--
-- Name: user_password_resets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_password_resets (
    reset_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    reset_token character varying(255) NOT NULL,
    is_used boolean DEFAULT false,
    expires_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: user_sessions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_sessions (
    session_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    session_token character varying(255) NOT NULL,
    device_info jsonb,
    ip_address inet,
    expires_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: user_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_settings (
    setting_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    theme character varying(10) DEFAULT 'light'::character varying,
    notification_enabled boolean DEFAULT true,
    email_notifications boolean DEFAULT true,
    privacy_profile_public boolean DEFAULT true,
    privacy_show_online_status boolean DEFAULT true,
    privacy_allow_anonymous_chats boolean DEFAULT true,
    updated_at timestamp with time zone DEFAULT now(),
    CONSTRAINT user_settings_theme_check CHECK (((theme)::text = ANY ((ARRAY['light'::character varying, 'dark'::character varying, 'system'::character varying])::text[])))
);


--
-- Name: TABLE user_settings; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.user_settings IS 'To store user settings [but not responsive in web] [Perfectly filled, no left-over cols]';


--
-- Name: user_verifications; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_verifications (
    verification_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    verification_type character varying(20) NOT NULL,
    otp_code character varying(6) NOT NULL,
    verification_token character varying(255),
    is_used boolean DEFAULT false,
    expires_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    CONSTRAINT user_verifications_verification_type_check CHECK (((verification_type)::text = ANY ((ARRAY['signup'::character varying, 'reset_password'::character varying, 'change_email'::character varying])::text[])))
);


--
-- Name: TABLE user_verifications; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.user_verifications IS 'For OTP verifications [Perfectly filled, no left-over cols]';


--
-- Name: users; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.users (
    user_id uuid DEFAULT gen_random_uuid() NOT NULL,
    roll_no character varying(10) NOT NULL,
    name character varying(100) NOT NULL,
    gender character varying(10) NOT NULL,
    branch character varying(50) NOT NULL,
    password_hash character varying(255) NOT NULL,
    dp_url text,
    dob date,
    bio text,
    is_verified boolean DEFAULT false,
    is_active boolean DEFAULT true,
    last_login timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    instagram_url text,
    twitter_url text,
    linkedin_url text,
    CONSTRAINT users_gender_check CHECK (((gender)::text = ANY ((ARRAY['male'::character varying, 'female'::character varying, 'other'::character varying])::text[])))
);


--
-- Name: TABLE users; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.users IS 'For User Data Collection [Perfectly filled, no redundancy]';


--
-- Name: COLUMN users.instagram_url; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.instagram_url IS 'Instagram profile URL';


--
-- Name: COLUMN users.twitter_url; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.twitter_url IS 'Twitter/X profile URL';


--
-- Name: COLUMN users.linkedin_url; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.linkedin_url IS 'LinkedIn profile URL';


--
-- Name: votes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.votes (
    vote_id uuid DEFAULT gen_random_uuid() NOT NULL,
    poll_id uuid NOT NULL,
    user_id uuid,
    anonymous_identity_id uuid,
    vote_value boolean,
    voted_at timestamp with time zone DEFAULT now(),
    option_id uuid,
    CONSTRAINT check_vote_source CHECK ((((user_id IS NOT NULL) AND (anonymous_identity_id IS NULL)) OR ((user_id IS NULL) AND (anonymous_identity_id IS NOT NULL))))
);


--
-- Name: TABLE votes; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.votes IS 'To store the votes [Perfectly filled, no left over cols]';


--
-- Name: anonymous_identities anonymous_identities_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.anonymous_identities
    ADD CONSTRAINT anonymous_identities_pkey PRIMARY KEY (identity_id);


--
-- Name: anonymous_identities anonymous_identities_random_string_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.anonymous_identities
    ADD CONSTRAINT anonymous_identities_random_string_key UNIQUE (random_string);


--
-- Name: audit_logs audit_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_pkey PRIMARY KEY (log_id);


--
-- Name: chat_conversations chat_conversations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_conversations
    ADD CONSTRAINT chat_conversations_pkey PRIMARY KEY (conversation_id);


--
-- Name: chat_messages chat_messages_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_messages
    ADD CONSTRAINT chat_messages_pkey PRIMARY KEY (message_id);


--
-- Name: chat_requests chat_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_requests
    ADD CONSTRAINT chat_requests_pkey PRIMARY KEY (request_id);


--
-- Name: chat_session_keys chat_session_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_session_keys
    ADD CONSTRAINT chat_session_keys_pkey PRIMARY KEY (id);


--
-- Name: chat_session_keys chat_session_keys_unique_user_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_session_keys
    ADD CONSTRAINT chat_session_keys_unique_user_key UNIQUE (session_key_id, encrypted_for_user_id);


--
-- Name: group_bans group_bans_group_id_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_bans
    ADD CONSTRAINT group_bans_group_id_user_id_key UNIQUE (group_id, user_id);


--
-- Name: group_bans group_bans_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_bans
    ADD CONSTRAINT group_bans_pkey PRIMARY KEY (ban_id);


--
-- Name: group_invites group_invites_invite_token_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_invites
    ADD CONSTRAINT group_invites_invite_token_key UNIQUE (invite_token);


--
-- Name: group_invites group_invites_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_invites
    ADD CONSTRAINT group_invites_pkey PRIMARY KEY (invite_id);


--
-- Name: group_members group_members_group_id_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_members
    ADD CONSTRAINT group_members_group_id_user_id_key UNIQUE (group_id, user_id);


--
-- Name: group_members group_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_members
    ADD CONSTRAINT group_members_pkey PRIMARY KEY (member_id);


--
-- Name: group_session_keys group_session_keys_group_id_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_session_keys
    ADD CONSTRAINT group_session_keys_group_id_user_id_key UNIQUE (group_id, user_id);


--
-- Name: group_session_keys group_session_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_session_keys
    ADD CONSTRAINT group_session_keys_pkey PRIMARY KEY (key_id);


--
-- Name: groups groups_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.groups
    ADD CONSTRAINT groups_pkey PRIMARY KEY (group_id);


--
-- Name: media_uploads media_uploads_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.media_uploads
    ADD CONSTRAINT media_uploads_pkey PRIMARY KEY (media_id);


--
-- Name: message_edit_history message_edit_history_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_edit_history
    ADD CONSTRAINT message_edit_history_pkey PRIMARY KEY (edit_id);


--
-- Name: message_reactions message_reactions_message_id_user_id_emoji_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_reactions
    ADD CONSTRAINT message_reactions_message_id_user_id_emoji_key UNIQUE (message_id, user_id, emoji);


--
-- Name: message_reactions message_reactions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_reactions
    ADD CONSTRAINT message_reactions_pkey PRIMARY KEY (reaction_id);


--
-- Name: message_status message_status_message_id_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_status
    ADD CONSTRAINT message_status_message_id_user_id_key UNIQUE (message_id, user_id);


--
-- Name: message_status message_status_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_status
    ADD CONSTRAINT message_status_pkey PRIMARY KEY (status_id);


--
-- Name: poll_options poll_options_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.poll_options
    ADD CONSTRAINT poll_options_pkey PRIMARY KEY (option_id);


--
-- Name: poll_options poll_options_poll_id_option_text_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.poll_options
    ADD CONSTRAINT poll_options_poll_id_option_text_key UNIQUE (poll_id, option_text);


--
-- Name: polls polls_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.polls
    ADD CONSTRAINT polls_pkey PRIMARY KEY (poll_id);


--
-- Name: reports reports_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_pkey PRIMARY KEY (report_id);


--
-- Name: system_notifications system_notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.system_notifications
    ADD CONSTRAINT system_notifications_pkey PRIMARY KEY (notification_id);


--
-- Name: user_blocks user_blocks_blocker_id_blocked_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_blocks
    ADD CONSTRAINT user_blocks_blocker_id_blocked_id_key UNIQUE (blocker_id, blocked_id);


--
-- Name: user_blocks user_blocks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_blocks
    ADD CONSTRAINT user_blocks_pkey PRIMARY KEY (block_id);


--
-- Name: user_encryption_keys user_encryption_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_encryption_keys
    ADD CONSTRAINT user_encryption_keys_pkey PRIMARY KEY (user_encrypt_id);


--
-- Name: user_encryption_keys user_encryption_keys_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_encryption_keys
    ADD CONSTRAINT user_encryption_keys_user_id_key UNIQUE (user_id);


--
-- Name: user_password_resets user_password_resets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_password_resets
    ADD CONSTRAINT user_password_resets_pkey PRIMARY KEY (reset_id);


--
-- Name: user_password_resets user_password_resets_reset_token_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_password_resets
    ADD CONSTRAINT user_password_resets_reset_token_key UNIQUE (reset_token);


--
-- Name: user_sessions user_sessions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_sessions
    ADD CONSTRAINT user_sessions_pkey PRIMARY KEY (session_id);


--
-- Name: user_sessions user_sessions_session_token_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_sessions
    ADD CONSTRAINT user_sessions_session_token_key UNIQUE (session_token);


--
-- Name: user_settings user_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_settings
    ADD CONSTRAINT user_settings_pkey PRIMARY KEY (setting_id);


--
-- Name: user_settings user_settings_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_settings
    ADD CONSTRAINT user_settings_user_id_key UNIQUE (user_id);


--
-- Name: user_verifications user_verifications_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_verifications
    ADD CONSTRAINT user_verifications_pkey PRIMARY KEY (verification_id);


--
-- Name: user_verifications user_verifications_verification_token_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_verifications
    ADD CONSTRAINT user_verifications_verification_token_key UNIQUE (verification_token);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (user_id);


--
-- Name: users users_roll_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_roll_no_key UNIQUE (roll_no);


--
-- Name: votes votes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.votes
    ADD CONSTRAINT votes_pkey PRIMARY KEY (vote_id);


--
-- Name: chat_conversations_users_initiator_unique_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX chat_conversations_users_initiator_unique_idx ON public.chat_conversations USING btree (user1_id, user2_id, COALESCE(anonymous_initiator_id, '00000000-0000-0000-0000-000000000000'::uuid));


--
-- Name: idx_anon_identities_active; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_anon_identities_active ON public.anonymous_identities USING btree (is_active);


--
-- Name: idx_anon_identities_conversation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_anon_identities_conversation ON public.anonymous_identities USING btree (conversation_id);


--
-- Name: idx_anon_identities_custom_name; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_anon_identities_custom_name ON public.anonymous_identities USING btree (receiver_custom_name) WHERE (receiver_custom_name IS NOT NULL);


--
-- Name: idx_anon_identities_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_anon_identities_group ON public.anonymous_identities USING btree (group_id);


--
-- Name: idx_anon_identities_random; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_anon_identities_random ON public.anonymous_identities USING btree (random_string);


--
-- Name: idx_anon_identities_target; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_anon_identities_target ON public.anonymous_identities USING btree (target_user_id);


--
-- Name: idx_anon_identities_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_anon_identities_user ON public.anonymous_identities USING btree (user_id);


--
-- Name: idx_audit_logs_action; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_logs_action ON public.audit_logs USING btree (action_type);


--
-- Name: idx_audit_logs_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_logs_created ON public.audit_logs USING btree (created_at DESC);


--
-- Name: idx_audit_logs_entity; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_logs_entity ON public.audit_logs USING btree (entity_type, entity_id);


--
-- Name: idx_audit_logs_ip; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_logs_ip ON public.audit_logs USING btree (ip_address);


--
-- Name: idx_audit_logs_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_logs_user ON public.audit_logs USING btree (user_id);


--
-- Name: idx_chat_keys_composite; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_keys_composite ON public.chat_session_keys USING btree (conversation_id, group_id, encrypted_for_user_id);


--
-- Name: idx_chat_keys_conversation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_keys_conversation ON public.chat_session_keys USING btree (conversation_id);


--
-- Name: idx_chat_keys_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_keys_group ON public.chat_session_keys USING btree (group_id);


--
-- Name: idx_chat_keys_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_keys_user ON public.chat_session_keys USING btree (encrypted_for_user_id);


--
-- Name: idx_chat_requests_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_requests_created ON public.chat_requests USING btree (created_at DESC);


--
-- Name: idx_chat_requests_expires; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_requests_expires ON public.chat_requests USING btree (expires_at);


--
-- Name: idx_chat_requests_receiver; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_requests_receiver ON public.chat_requests USING btree (receiver_id, status);


--
-- Name: idx_chat_requests_sender; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_requests_sender ON public.chat_requests USING btree (sender_id, status);


--
-- Name: idx_chat_requests_sender_receiver; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_requests_sender_receiver ON public.chat_requests USING btree (sender_id, receiver_id);


--
-- Name: idx_chat_requests_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_requests_type ON public.chat_requests USING btree (request_type);


--
-- Name: idx_chat_session_keys_grouping; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_chat_session_keys_grouping ON public.chat_session_keys USING btree (session_key_id);


--
-- Name: idx_conversations_accepted; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_conversations_accepted ON public.chat_conversations USING btree (is_accepted);


--
-- Name: idx_conversations_blocked; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_conversations_blocked ON public.chat_conversations USING btree (is_blocked);


--
-- Name: idx_conversations_last_message; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_conversations_last_message ON public.chat_conversations USING btree (last_message_at DESC);


--
-- Name: idx_conversations_user1; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_conversations_user1 ON public.chat_conversations USING btree (user1_id);


--
-- Name: idx_conversations_user2; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_conversations_user2 ON public.chat_conversations USING btree (user2_id);


--
-- Name: idx_conversations_users_initiator; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_conversations_users_initiator ON public.chat_conversations USING btree (user1_id, user2_id, anonymous_initiator_id);


--
-- Name: idx_edit_history_message; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_edit_history_message ON public.message_edit_history USING btree (message_id, edited_at DESC);


--
-- Name: idx_group_bans_banned_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_bans_banned_by ON public.group_bans USING btree (banned_by);


--
-- Name: idx_group_bans_expires; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_bans_expires ON public.group_bans USING btree (expires_at);


--
-- Name: idx_group_bans_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_bans_group ON public.group_bans USING btree (group_id);


--
-- Name: idx_group_bans_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_bans_user ON public.group_bans USING btree (user_id);


--
-- Name: idx_group_invites_expires; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_invites_expires ON public.group_invites USING btree (expires_at);


--
-- Name: idx_group_invites_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_invites_group ON public.group_invites USING btree (group_id, status);


--
-- Name: idx_group_invites_invitee; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_invites_invitee ON public.group_invites USING btree (invitee_id, status);


--
-- Name: idx_group_invites_inviter; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_invites_inviter ON public.group_invites USING btree (invited_by);


--
-- Name: idx_group_members_admin; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_members_admin ON public.group_members USING btree (group_id) WHERE (is_admin = true);


--
-- Name: idx_group_members_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_members_group ON public.group_members USING btree (group_id);


--
-- Name: idx_group_members_joined; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_members_joined ON public.group_members USING btree (joined_at DESC);


--
-- Name: idx_group_members_owner; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_members_owner ON public.group_members USING btree (group_id) WHERE (is_owner = true);


--
-- Name: idx_group_members_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_members_user ON public.group_members USING btree (user_id);


--
-- Name: idx_group_session_keys_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_session_keys_group ON public.group_session_keys USING btree (group_id);


--
-- Name: idx_group_session_keys_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_group_session_keys_user ON public.group_session_keys USING btree (user_id);


--
-- Name: idx_groups_active; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_groups_active ON public.groups USING btree (is_active);


--
-- Name: idx_groups_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_groups_created_at ON public.groups USING btree (created_at DESC);


--
-- Name: idx_groups_creator; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_groups_creator ON public.groups USING btree (created_by);


--
-- Name: idx_groups_public; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_groups_public ON public.groups USING btree (is_public, created_at DESC);


--
-- Name: idx_media_uploads_bucket; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_media_uploads_bucket ON public.media_uploads USING btree (storage_bucket, storage_path);


--
-- Name: idx_media_uploads_conversation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_media_uploads_conversation ON public.media_uploads USING btree (conversation_id);


--
-- Name: idx_media_uploads_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_media_uploads_created ON public.media_uploads USING btree (created_at DESC);


--
-- Name: idx_media_uploads_expires; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_media_uploads_expires ON public.media_uploads USING btree (expires_at);


--
-- Name: idx_media_uploads_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_media_uploads_group ON public.media_uploads USING btree (group_id);


--
-- Name: idx_media_uploads_message; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_media_uploads_message ON public.media_uploads USING btree (message_id);


--
-- Name: idx_media_uploads_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_media_uploads_status ON public.media_uploads USING btree (upload_status);


--
-- Name: idx_media_uploads_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_media_uploads_user ON public.media_uploads USING btree (user_id);


--
-- Name: idx_message_reactions_message; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_message_reactions_message ON public.message_reactions USING btree (message_id);


--
-- Name: idx_message_reactions_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_message_reactions_user ON public.message_reactions USING btree (user_id);


--
-- Name: idx_message_status_delivered_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_message_status_delivered_at ON public.message_status USING btree (delivered_at);


--
-- Name: idx_message_status_message; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_message_status_message ON public.message_status USING btree (message_id);


--
-- Name: idx_message_status_read_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_message_status_read_at ON public.message_status USING btree (read_at);


--
-- Name: idx_message_status_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_message_status_status ON public.message_status USING btree (status);


--
-- Name: idx_message_status_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_message_status_user ON public.message_status USING btree (user_id);


--
-- Name: idx_message_status_user_message; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_message_status_user_message ON public.message_status USING btree (user_id, message_id);


--
-- Name: idx_messages_anonymous; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_anonymous ON public.chat_messages USING btree (anonymous_identity_id);


--
-- Name: idx_messages_conversation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_conversation ON public.chat_messages USING btree (conversation_id, created_at DESC);


--
-- Name: idx_messages_conversation_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_conversation_user ON public.chat_messages USING btree (conversation_id, sender_id);


--
-- Name: idx_messages_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_created_at ON public.chat_messages USING btree (created_at DESC);


--
-- Name: idx_messages_deleted; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_deleted ON public.chat_messages USING btree (is_deleted);


--
-- Name: idx_messages_deleted_for_everyone; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_deleted_for_everyone ON public.chat_messages USING btree (deleted_for_everyone);


--
-- Name: idx_messages_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_group ON public.chat_messages USING btree (group_id, created_at DESC);


--
-- Name: idx_messages_group_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_group_user ON public.chat_messages USING btree (group_id, sender_id);


--
-- Name: idx_messages_parent; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_parent ON public.chat_messages USING btree (parent_message_id);


--
-- Name: idx_messages_sender; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_sender ON public.chat_messages USING btree (sender_id);


--
-- Name: idx_messages_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_messages_type ON public.chat_messages USING btree (message_type);


--
-- Name: idx_notifications_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notifications_created ON public.system_notifications USING btree (created_at DESC);


--
-- Name: idx_notifications_expires; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notifications_expires ON public.system_notifications USING btree (expires_at);


--
-- Name: idx_notifications_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notifications_type ON public.system_notifications USING btree (notification_type);


--
-- Name: idx_notifications_unread; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notifications_unread ON public.system_notifications USING btree (user_id) WHERE (is_read = false);


--
-- Name: idx_notifications_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notifications_user ON public.system_notifications USING btree (user_id, is_read, created_at DESC);


--
-- Name: idx_password_resets_token; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_password_resets_token ON public.user_password_resets USING btree (reset_token);


--
-- Name: idx_password_resets_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_password_resets_user_id ON public.user_password_resets USING btree (user_id);


--
-- Name: idx_poll_options_poll; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_poll_options_poll ON public.poll_options USING btree (poll_id);


--
-- Name: idx_polls_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_polls_created_at ON public.polls USING btree (created_at DESC);


--
-- Name: idx_polls_creator; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_polls_creator ON public.polls USING btree (created_by);


--
-- Name: idx_polls_expires; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_polls_expires ON public.polls USING btree (expires_at);


--
-- Name: idx_polls_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_polls_group ON public.polls USING btree (group_id, status, expires_at);


--
-- Name: idx_polls_parent; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_polls_parent ON public.polls USING btree (parent_poll_id);


--
-- Name: idx_polls_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_polls_status ON public.polls USING btree (status);


--
-- Name: idx_polls_target; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_polls_target ON public.polls USING btree (target_user_id);


--
-- Name: idx_polls_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_polls_type ON public.polls USING btree (poll_type);


--
-- Name: idx_reports_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_created ON public.reports USING btree (created_at DESC);


--
-- Name: idx_reports_reported_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_reported_group ON public.reports USING btree (reported_group_id);


--
-- Name: idx_reports_reported_message; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_reported_message ON public.reports USING btree (reported_message_id);


--
-- Name: idx_reports_reported_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_reported_user ON public.reports USING btree (reported_user_id);


--
-- Name: idx_reports_reporter; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_reporter ON public.reports USING btree (reporter_user_id);


--
-- Name: idx_reports_resolved; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_resolved ON public.reports USING btree (resolved_at);


--
-- Name: idx_reports_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_status ON public.reports USING btree (status);


--
-- Name: idx_reports_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_type ON public.reports USING btree (report_type);


--
-- Name: idx_settings_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_settings_user_id ON public.user_settings USING btree (user_id);


--
-- Name: idx_unique_active_group_poll_no_target; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_unique_active_group_poll_no_target ON public.polls USING btree (group_id, poll_type) WHERE (((status)::text = 'active'::text) AND (target_user_id IS NULL));


--
-- Name: idx_unique_active_poll_per_target; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_unique_active_poll_per_target ON public.polls USING btree (group_id, target_user_id, poll_type) WHERE (((status)::text = 'active'::text) AND (target_user_id IS NOT NULL));


--
-- Name: idx_unique_pending_invite; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_unique_pending_invite ON public.group_invites USING btree (group_id, invitee_id) WHERE ((status)::text = 'pending'::text);


--
-- Name: idx_unique_pending_request; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_unique_pending_request ON public.chat_requests USING btree (sender_id, receiver_id, request_type) WHERE ((status)::text = 'pending'::text);


--
-- Name: idx_unique_vote_anonymous; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_unique_vote_anonymous ON public.votes USING btree (poll_id, anonymous_identity_id) WHERE (anonymous_identity_id IS NOT NULL);


--
-- Name: idx_unique_vote_user; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_unique_vote_user ON public.votes USING btree (poll_id, user_id) WHERE (user_id IS NOT NULL);


--
-- Name: idx_user_blocks_blocked; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_blocks_blocked ON public.user_blocks USING btree (blocked_id);


--
-- Name: idx_user_blocks_blocker; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_blocks_blocker ON public.user_blocks USING btree (blocker_id);


--
-- Name: idx_user_blocks_expires; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_blocks_expires ON public.user_blocks USING btree (expires_at);


--
-- Name: idx_user_keys_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_keys_user ON public.user_encryption_keys USING btree (user_id);


--
-- Name: idx_user_keys_version; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_keys_version ON public.user_encryption_keys USING btree (key_version);


--
-- Name: idx_user_sessions_token; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_sessions_token ON public.user_sessions USING btree (session_token);


--
-- Name: idx_user_sessions_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_sessions_user ON public.user_sessions USING btree (user_id);


--
-- Name: idx_user_verifications_token; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_verifications_token ON public.user_verifications USING btree (verification_token);


--
-- Name: idx_user_verifications_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_user_verifications_user ON public.user_verifications USING btree (user_id);


--
-- Name: idx_users_branch; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_users_branch ON public.users USING btree (branch);


--
-- Name: idx_users_roll_no; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_users_roll_no ON public.users USING btree (roll_no);


--
-- Name: idx_votes_anonymous; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_votes_anonymous ON public.votes USING btree (anonymous_identity_id);


--
-- Name: idx_votes_option; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_votes_option ON public.votes USING btree (option_id);


--
-- Name: idx_votes_poll; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_votes_poll ON public.votes USING btree (poll_id);


--
-- Name: idx_votes_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_votes_user ON public.votes USING btree (user_id);


--
-- Name: idx_votes_value; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_votes_value ON public.votes USING btree (vote_value);


--
-- Name: idx_votes_voted_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_votes_voted_at ON public.votes USING btree (voted_at DESC);


--
-- Name: chat_messages auto_create_message_status; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER auto_create_message_status AFTER INSERT ON public.chat_messages FOR EACH ROW EXECUTE FUNCTION public.create_message_status_for_participants();


--
-- Name: group_members auto_promote_on_admin_removal; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER auto_promote_on_admin_removal AFTER DELETE OR UPDATE ON public.group_members FOR EACH ROW EXECUTE FUNCTION public.promote_random_admin_on_empty();


--
-- Name: group_members auto_promote_on_admin_role_change; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER auto_promote_on_admin_role_change AFTER DELETE OR UPDATE OF is_admin, is_owner ON public.group_members FOR EACH ROW EXECUTE FUNCTION public.promote_random_admin_on_empty();


--
-- Name: chat_requests check_expired_requests; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER check_expired_requests BEFORE INSERT OR UPDATE ON public.chat_requests FOR EACH ROW EXECUTE FUNCTION public.expire_old_requests();


--
-- Name: chat_requests handle_accepted_request; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER handle_accepted_request AFTER UPDATE ON public.chat_requests FOR EACH ROW EXECUTE FUNCTION public.create_conversation_on_accept();


--
-- Name: group_members set_member_permissions; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER set_member_permissions BEFORE INSERT OR UPDATE ON public.group_members FOR EACH ROW EXECUTE FUNCTION public.update_member_permissions();


--
-- Name: polls trg_execute_passed_poll; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_execute_passed_poll BEFORE UPDATE OF status ON public.polls FOR EACH ROW EXECUTE FUNCTION public.fn_execute_passed_poll();


--
-- Name: votes trg_update_poll_stats; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_update_poll_stats AFTER INSERT OR DELETE OR UPDATE ON public.votes FOR EACH ROW EXECUTE FUNCTION public.fn_update_poll_stats();


--
-- Name: system_notifications trigger_expire_notifications; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_expire_notifications BEFORE INSERT OR UPDATE ON public.system_notifications FOR EACH ROW EXECUTE FUNCTION public.expire_old_notifications();


--
-- Name: media_uploads trigger_expired_media; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_expired_media BEFORE INSERT OR UPDATE ON public.media_uploads FOR EACH ROW EXECUTE FUNCTION public.delete_expired_media();


--
-- Name: polls trigger_manage_poll_lifecycle; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_manage_poll_lifecycle BEFORE UPDATE ON public.polls FOR EACH ROW EXECUTE FUNCTION public.manage_poll_lifecycle();


--
-- Name: user_encryption_keys trigger_single_key_per_user; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_single_key_per_user BEFORE INSERT ON public.user_encryption_keys FOR EACH ROW EXECUTE FUNCTION public.enforce_single_active_key();


--
-- Name: user_blocks trigger_unblock_expired; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_unblock_expired BEFORE INSERT OR UPDATE ON public.user_blocks FOR EACH ROW EXECUTE FUNCTION public.unblock_expired_users();


--
-- Name: user_blocks trigger_unblock_sync; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_unblock_sync AFTER DELETE ON public.user_blocks FOR EACH ROW EXECUTE FUNCTION public.after_unblock_sync();


--
-- Name: chat_messages trigger_update_message_edited_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_update_message_edited_at BEFORE UPDATE ON public.chat_messages FOR EACH ROW EXECUTE FUNCTION public.update_message_edited_at();


--
-- Name: media_uploads trigger_validate_file_size; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_validate_file_size BEFORE INSERT OR UPDATE ON public.media_uploads FOR EACH ROW EXECUTE FUNCTION public.validate_file_size();


--
-- Name: chat_session_keys trigger_validate_session_key; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trigger_validate_session_key BEFORE INSERT OR UPDATE ON public.chat_session_keys FOR EACH ROW EXECUTE FUNCTION public.validate_chat_session_key();


--
-- Name: chat_conversations update_chat_conversations_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_chat_conversations_updated_at BEFORE UPDATE ON public.chat_conversations FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: chat_session_keys update_chat_keys_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_chat_keys_updated_at BEFORE UPDATE ON public.chat_session_keys FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: chat_messages update_chat_messages_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_chat_messages_updated_at BEFORE UPDATE ON public.chat_messages FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: chat_requests update_chat_requests_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_chat_requests_updated_at BEFORE UPDATE ON public.chat_requests FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: chat_messages update_conversation_timestamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_conversation_timestamp AFTER INSERT ON public.chat_messages FOR EACH ROW EXECUTE FUNCTION public.update_conversation_last_message();


--
-- Name: message_status update_delivery_timestamps; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_delivery_timestamps BEFORE UPDATE ON public.message_status FOR EACH ROW EXECUTE FUNCTION public.update_delivery_status();


--
-- Name: chat_messages update_group_timestamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_group_timestamp AFTER INSERT ON public.chat_messages FOR EACH ROW EXECUTE FUNCTION public.update_group_last_activity();


--
-- Name: groups update_groups_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_groups_updated_at BEFORE UPDATE ON public.groups FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: media_uploads update_media_uploads_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_media_uploads_updated_at BEFORE UPDATE ON public.media_uploads FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: polls update_polls_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_polls_updated_at BEFORE UPDATE ON public.polls FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: user_encryption_keys update_user_keys_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_user_keys_updated_at BEFORE UPDATE ON public.user_encryption_keys FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: users update_users_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER update_users_updated_at BEFORE UPDATE ON public.users FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: anonymous_identities anonymous_identities_conversation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.anonymous_identities
    ADD CONSTRAINT anonymous_identities_conversation_id_fkey FOREIGN KEY (conversation_id) REFERENCES public.chat_conversations(conversation_id) ON DELETE CASCADE;


--
-- Name: anonymous_identities anonymous_identities_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.anonymous_identities
    ADD CONSTRAINT anonymous_identities_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: anonymous_identities anonymous_identities_target_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.anonymous_identities
    ADD CONSTRAINT anonymous_identities_target_user_id_fkey FOREIGN KEY (target_user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: anonymous_identities anonymous_identities_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.anonymous_identities
    ADD CONSTRAINT anonymous_identities_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: audit_logs audit_logs_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE SET NULL;


--
-- Name: chat_conversations chat_conversations_anonymous_initiator_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_conversations
    ADD CONSTRAINT chat_conversations_anonymous_initiator_id_fkey FOREIGN KEY (anonymous_initiator_id) REFERENCES public.anonymous_identities(identity_id) ON DELETE SET NULL;


--
-- Name: chat_conversations chat_conversations_blocked_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_conversations
    ADD CONSTRAINT chat_conversations_blocked_by_user_id_fkey FOREIGN KEY (blocked_by_user_id) REFERENCES public.users(user_id) ON DELETE SET NULL;


--
-- Name: chat_conversations chat_conversations_user1_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_conversations
    ADD CONSTRAINT chat_conversations_user1_id_fkey FOREIGN KEY (user1_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: chat_conversations chat_conversations_user2_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_conversations
    ADD CONSTRAINT chat_conversations_user2_id_fkey FOREIGN KEY (user2_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: chat_messages chat_messages_anonymous_identity_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_messages
    ADD CONSTRAINT chat_messages_anonymous_identity_id_fkey FOREIGN KEY (anonymous_identity_id) REFERENCES public.anonymous_identities(identity_id) ON DELETE SET NULL;


--
-- Name: chat_messages chat_messages_conversation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_messages
    ADD CONSTRAINT chat_messages_conversation_id_fkey FOREIGN KEY (conversation_id) REFERENCES public.chat_conversations(conversation_id) ON DELETE CASCADE;


--
-- Name: chat_messages chat_messages_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_messages
    ADD CONSTRAINT chat_messages_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: chat_messages chat_messages_parent_message_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_messages
    ADD CONSTRAINT chat_messages_parent_message_id_fkey FOREIGN KEY (parent_message_id) REFERENCES public.chat_messages(message_id) ON DELETE SET NULL;


--
-- Name: chat_messages chat_messages_sender_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_messages
    ADD CONSTRAINT chat_messages_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: chat_requests chat_requests_anonymous_identity_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_requests
    ADD CONSTRAINT chat_requests_anonymous_identity_id_fkey FOREIGN KEY (anonymous_identity_id) REFERENCES public.anonymous_identities(identity_id) ON DELETE SET NULL;


--
-- Name: chat_requests chat_requests_receiver_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_requests
    ADD CONSTRAINT chat_requests_receiver_id_fkey FOREIGN KEY (receiver_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: chat_requests chat_requests_sender_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_requests
    ADD CONSTRAINT chat_requests_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: chat_session_keys chat_session_keys_conversation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_session_keys
    ADD CONSTRAINT chat_session_keys_conversation_id_fkey FOREIGN KEY (conversation_id) REFERENCES public.chat_conversations(conversation_id) ON DELETE CASCADE;


--
-- Name: chat_session_keys chat_session_keys_encrypted_for_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_session_keys
    ADD CONSTRAINT chat_session_keys_encrypted_for_user_id_fkey FOREIGN KEY (encrypted_for_user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: chat_session_keys chat_session_keys_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_session_keys
    ADD CONSTRAINT chat_session_keys_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: chat_requests fk_chat_requests_anonymous_identity; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chat_requests
    ADD CONSTRAINT fk_chat_requests_anonymous_identity FOREIGN KEY (anonymous_identity_id) REFERENCES public.anonymous_identities(identity_id) ON DELETE SET NULL;


--
-- Name: group_bans group_bans_banned_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_bans
    ADD CONSTRAINT group_bans_banned_by_fkey FOREIGN KEY (banned_by) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: group_bans group_bans_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_bans
    ADD CONSTRAINT group_bans_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: group_bans group_bans_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_bans
    ADD CONSTRAINT group_bans_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: group_invites group_invites_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_invites
    ADD CONSTRAINT group_invites_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: group_invites group_invites_invited_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_invites
    ADD CONSTRAINT group_invites_invited_by_fkey FOREIGN KEY (invited_by) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: group_invites group_invites_invitee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_invites
    ADD CONSTRAINT group_invites_invitee_id_fkey FOREIGN KEY (invitee_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: group_members group_members_anonymous_identity_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_members
    ADD CONSTRAINT group_members_anonymous_identity_id_fkey FOREIGN KEY (anonymous_identity_id) REFERENCES public.anonymous_identities(identity_id) ON DELETE SET NULL;


--
-- Name: group_members group_members_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_members
    ADD CONSTRAINT group_members_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: group_members group_members_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_members
    ADD CONSTRAINT group_members_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: group_session_keys group_session_keys_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_session_keys
    ADD CONSTRAINT group_session_keys_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: group_session_keys group_session_keys_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_session_keys
    ADD CONSTRAINT group_session_keys_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: groups groups_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.groups
    ADD CONSTRAINT groups_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(user_id) ON DELETE SET NULL;


--
-- Name: media_uploads media_uploads_conversation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.media_uploads
    ADD CONSTRAINT media_uploads_conversation_id_fkey FOREIGN KEY (conversation_id) REFERENCES public.chat_conversations(conversation_id) ON DELETE CASCADE;


--
-- Name: media_uploads media_uploads_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.media_uploads
    ADD CONSTRAINT media_uploads_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: media_uploads media_uploads_message_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.media_uploads
    ADD CONSTRAINT media_uploads_message_id_fkey FOREIGN KEY (message_id) REFERENCES public.chat_messages(message_id) ON DELETE SET NULL;


--
-- Name: media_uploads media_uploads_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.media_uploads
    ADD CONSTRAINT media_uploads_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: message_edit_history message_edit_history_message_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_edit_history
    ADD CONSTRAINT message_edit_history_message_id_fkey FOREIGN KEY (message_id) REFERENCES public.chat_messages(message_id) ON DELETE CASCADE;


--
-- Name: message_reactions message_reactions_message_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_reactions
    ADD CONSTRAINT message_reactions_message_id_fkey FOREIGN KEY (message_id) REFERENCES public.chat_messages(message_id) ON DELETE CASCADE;


--
-- Name: message_reactions message_reactions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_reactions
    ADD CONSTRAINT message_reactions_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: message_status message_status_message_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_status
    ADD CONSTRAINT message_status_message_id_fkey FOREIGN KEY (message_id) REFERENCES public.chat_messages(message_id) ON DELETE CASCADE;


--
-- Name: message_status message_status_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.message_status
    ADD CONSTRAINT message_status_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: poll_options poll_options_poll_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.poll_options
    ADD CONSTRAINT poll_options_poll_id_fkey FOREIGN KEY (poll_id) REFERENCES public.polls(poll_id) ON DELETE CASCADE;


--
-- Name: polls polls_cancelled_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.polls
    ADD CONSTRAINT polls_cancelled_by_fkey FOREIGN KEY (cancelled_by) REFERENCES public.users(user_id) ON DELETE SET NULL;


--
-- Name: polls polls_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.polls
    ADD CONSTRAINT polls_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: polls polls_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.polls
    ADD CONSTRAINT polls_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: polls polls_parent_poll_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.polls
    ADD CONSTRAINT polls_parent_poll_id_fkey FOREIGN KEY (parent_poll_id) REFERENCES public.polls(poll_id) ON DELETE SET NULL;


--
-- Name: polls polls_target_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.polls
    ADD CONSTRAINT polls_target_user_id_fkey FOREIGN KEY (target_user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: reports reports_reported_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_reported_group_id_fkey FOREIGN KEY (reported_group_id) REFERENCES public.groups(group_id) ON DELETE CASCADE;


--
-- Name: reports reports_reported_message_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_reported_message_id_fkey FOREIGN KEY (reported_message_id) REFERENCES public.chat_messages(message_id) ON DELETE CASCADE;


--
-- Name: reports reports_reported_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_reported_user_id_fkey FOREIGN KEY (reported_user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: reports reports_reporter_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_reporter_user_id_fkey FOREIGN KEY (reporter_user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: reports reports_resolved_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_resolved_by_fkey FOREIGN KEY (resolved_by) REFERENCES public.users(user_id) ON DELETE SET NULL;


--
-- Name: system_notifications system_notifications_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.system_notifications
    ADD CONSTRAINT system_notifications_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: user_blocks user_blocks_blocked_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_blocks
    ADD CONSTRAINT user_blocks_blocked_id_fkey FOREIGN KEY (blocked_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: user_blocks user_blocks_blocker_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_blocks
    ADD CONSTRAINT user_blocks_blocker_id_fkey FOREIGN KEY (blocker_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: user_encryption_keys user_encryption_keys_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_encryption_keys
    ADD CONSTRAINT user_encryption_keys_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: user_password_resets user_password_resets_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_password_resets
    ADD CONSTRAINT user_password_resets_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: user_sessions user_sessions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_sessions
    ADD CONSTRAINT user_sessions_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: user_settings user_settings_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_settings
    ADD CONSTRAINT user_settings_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: user_verifications user_verifications_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_verifications
    ADD CONSTRAINT user_verifications_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: votes votes_option_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.votes
    ADD CONSTRAINT votes_option_id_fkey FOREIGN KEY (option_id) REFERENCES public.poll_options(option_id);


--
-- Name: votes votes_poll_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.votes
    ADD CONSTRAINT votes_poll_id_fkey FOREIGN KEY (poll_id) REFERENCES public.polls(poll_id) ON DELETE CASCADE;


--
-- Name: votes votes_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.votes
    ADD CONSTRAINT votes_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: polls Admin can cancel any active poll in group; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admin can cancel any active poll in group" ON public.polls FOR UPDATE USING ((((status)::text = 'active'::text) AND (EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = polls.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true)))))));


--
-- Name: group_members Admins can add members; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can add members" ON public.group_members FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_members.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: group_invites Admins can cancel invites; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can cancel invites" ON public.group_invites FOR DELETE USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_invites.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: group_bans Admins can create bans; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can create bans" ON public.group_bans FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_bans.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: group_invites Admins can create invites; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can create invites" ON public.group_invites FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_invites.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: media_uploads Admins can delete group media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can delete group media" ON public.media_uploads FOR DELETE USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = media_uploads.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: chat_messages Admins can delete group messages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can delete group messages" ON public.chat_messages FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = chat_messages.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true)))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = chat_messages.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: group_bans Admins can manage bans; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can manage bans" ON public.group_bans USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_bans.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: group_members Admins can remove members; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can remove members" ON public.group_members FOR DELETE USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_members.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: reports Admins can resolve reports; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can resolve reports" ON public.reports FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM public.users u
  WHERE (((u.user_id)::text = (auth.uid())::text) AND (u.is_verified = true))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM public.users u
  WHERE (((u.user_id)::text = (auth.uid())::text) AND (u.is_verified = true)))));


--
-- Name: group_members Admins can update member roles; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can update member roles" ON public.group_members FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_members.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: audit_logs Admins can view audit logs; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can view audit logs" ON public.audit_logs FOR SELECT USING (false);


--
-- Name: group_bans Admins can view group bans; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can view group bans" ON public.group_bans FOR SELECT USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_bans.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: group_invites Admins can view group invites; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can view group invites" ON public.group_invites FOR SELECT USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_invites.group_id) AND ((gm.user_id)::text = (auth.uid())::text) AND ((gm.is_admin = true) OR (gm.is_owner = true))))));


--
-- Name: groups Anyone can view public groups; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Anyone can view public groups" ON public.groups FOR SELECT USING ((is_public = true));


--
-- Name: groups Authenticated users can create groups; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Authenticated users can create groups" ON public.groups FOR INSERT WITH CHECK ((auth.uid() IS NOT NULL));


--
-- Name: media_uploads Conversation participants can view media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Conversation participants can view media" ON public.media_uploads FOR SELECT USING ((conversation_id IN ( SELECT chat_conversations.conversation_id
   FROM public.chat_conversations
  WHERE (((chat_conversations.user1_id)::text = (auth.uid())::text) OR ((chat_conversations.user2_id)::text = (auth.uid())::text)))));


--
-- Name: polls Creator can cancel own active poll; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Creator can cancel own active poll" ON public.polls FOR UPDATE USING ((((created_by)::text = (auth.uid())::text) AND ((status)::text = 'active'::text)));


--
-- Name: groups Creators can delete their groups; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Creators can delete their groups" ON public.groups FOR DELETE USING (((auth.uid())::text = (created_by)::text));


--
-- Name: groups Creators can update their groups; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Creators can update their groups" ON public.groups FOR UPDATE USING (((auth.uid())::text = (created_by)::text));


--
-- Name: groups Creators can view their groups; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Creators can view their groups" ON public.groups FOR SELECT USING (((auth.uid())::text = (created_by)::text));


--
-- Name: polls Group members can create polls; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Group members can create polls" ON public.polls FOR INSERT WITH CHECK ((group_id IN ( SELECT gm.group_id
   FROM public.group_members gm
  WHERE (((gm.user_id)::text = (auth.uid())::text) AND (gm.is_admin = true)))));


--
-- Name: media_uploads Group members can view media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Group members can view media" ON public.media_uploads FOR SELECT USING ((group_id IN ( SELECT group_members.group_id
   FROM public.group_members
  WHERE ((group_members.user_id)::text = (auth.uid())::text))));


--
-- Name: group_members Group members can view other members; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Group members can view other members" ON public.group_members FOR SELECT USING ((EXISTS ( SELECT 1
   FROM public.group_members gm
  WHERE ((gm.group_id = group_members.group_id) AND ((gm.user_id)::text = (auth.uid())::text)))));


--
-- Name: polls Group members can view polls; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Group members can view polls" ON public.polls FOR SELECT USING ((group_id IN ( SELECT group_members.group_id
   FROM public.group_members
  WHERE ((group_members.user_id)::text = (auth.uid())::text))));


--
-- Name: votes Group members can view votes; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Group members can view votes" ON public.votes FOR SELECT USING ((poll_id IN ( SELECT p.poll_id
   FROM (public.polls p
     JOIN public.group_members gm ON ((p.group_id = gm.group_id)))
  WHERE ((gm.user_id)::text = (auth.uid())::text))));


--
-- Name: votes Group members can vote; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Group members can vote" ON public.votes FOR INSERT WITH CHECK (((poll_id IN ( SELECT p.poll_id
   FROM (public.polls p
     JOIN public.group_members gm ON ((p.group_id = gm.group_id)))
  WHERE (((gm.user_id)::text = (auth.uid())::text) AND ((p.status)::text = 'active'::text)))) AND (((user_id)::text = (auth.uid())::text) OR (anonymous_identity_id IS NOT NULL))));


--
-- Name: group_invites Invitees can respond to invites; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Invitees can respond to invites" ON public.group_invites FOR UPDATE USING (((auth.uid())::text = (invitee_id)::text)) WITH CHECK (((auth.uid())::text = (invitee_id)::text));


--
-- Name: group_invites Inviters can view sent invites; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Inviters can view sent invites" ON public.group_invites FOR SELECT USING (((auth.uid())::text = (invited_by)::text));


--
-- Name: group_members Members can update own anonymity; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members can update own anonymity" ON public.group_members FOR UPDATE USING (((auth.uid())::text = (user_id)::text));


--
-- Name: audit_logs No deletions from audit logs; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "No deletions from audit logs" ON public.audit_logs FOR DELETE USING (false);


--
-- Name: audit_logs No updates to audit logs; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "No updates to audit logs" ON public.audit_logs FOR UPDATE USING (false);


--
-- Name: chat_requests Receivers can respond to requests; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Receivers can respond to requests" ON public.chat_requests FOR UPDATE USING (((receiver_id)::text = (auth.uid())::text)) WITH CHECK (((receiver_id)::text = (auth.uid())::text));


--
-- Name: chat_requests Senders can cancel requests; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Senders can cancel requests" ON public.chat_requests FOR DELETE USING ((((sender_id)::text = (auth.uid())::text) AND ((status)::text = 'pending'::text)));


--
-- Name: user_password_resets System access to password resets; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "System access to password resets" ON public.user_password_resets USING (false);


--
-- Name: user_verifications System access to verifications; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "System access to verifications" ON public.user_verifications USING (false);


--
-- Name: system_notifications System can create notifications; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "System can create notifications" ON public.system_notifications FOR INSERT WITH CHECK (true);


--
-- Name: audit_logs System can insert audit logs; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "System can insert audit logs" ON public.audit_logs FOR INSERT WITH CHECK (true);


--
-- Name: message_status System can insert status; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "System can insert status" ON public.message_status FOR INSERT WITH CHECK (true);


--
-- Name: chat_session_keys System can manage keys; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "System can manage keys" ON public.chat_session_keys USING (false);


--
-- Name: user_encryption_keys System can manage keys; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "System can manage keys" ON public.user_encryption_keys USING (false);


--
-- Name: anonymous_identities Users can create anonymous identities; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can create anonymous identities" ON public.anonymous_identities FOR INSERT WITH CHECK (((auth.uid())::text = (user_id)::text));


--
-- Name: user_blocks Users can create blocks; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can create blocks" ON public.user_blocks FOR INSERT WITH CHECK (((blocker_id)::text = (auth.uid())::text));


--
-- Name: chat_conversations Users can create conversations; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can create conversations" ON public.chat_conversations FOR INSERT WITH CHECK ((((auth.uid())::text = (user1_id)::text) OR ((auth.uid())::text = (user2_id)::text)));


--
-- Name: reports Users can create reports; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can create reports" ON public.reports FOR INSERT WITH CHECK (((reporter_user_id)::text = (auth.uid())::text));


--
-- Name: anonymous_identities Users can delete own anonymous identities; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can delete own anonymous identities" ON public.anonymous_identities FOR DELETE USING (((auth.uid())::text = (user_id)::text));


--
-- Name: user_blocks Users can delete own blocks; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can delete own blocks" ON public.user_blocks FOR DELETE USING (((blocker_id)::text = (auth.uid())::text));


--
-- Name: media_uploads Users can delete own media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can delete own media" ON public.media_uploads FOR DELETE USING (((user_id)::text = (auth.uid())::text));


--
-- Name: chat_messages Users can delete own messages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can delete own messages" ON public.chat_messages FOR UPDATE USING (((sender_id)::text = (auth.uid())::text)) WITH CHECK (((sender_id)::text = (auth.uid())::text));


--
-- Name: system_notifications Users can delete own notifications; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can delete own notifications" ON public.system_notifications FOR DELETE USING (((user_id)::text = (auth.uid())::text));


--
-- Name: votes Users can delete own votes; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can delete own votes" ON public.votes FOR DELETE USING ((((user_id)::text = (auth.uid())::text) AND (poll_id IN ( SELECT polls.poll_id
   FROM public.polls
  WHERE ((polls.status)::text = 'active'::text)))));


--
-- Name: chat_messages Users can edit own messages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can edit own messages" ON public.chat_messages FOR UPDATE USING (((sender_id)::text = (auth.uid())::text)) WITH CHECK (((sender_id)::text = (auth.uid())::text));


--
-- Name: user_settings Users can manage own settings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can manage own settings" ON public.user_settings USING (((auth.uid())::text = (user_id)::text));


--
-- Name: chat_messages Users can send group messages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can send group messages" ON public.chat_messages FOR INSERT WITH CHECK (((group_id IN ( SELECT gm.group_id
   FROM public.group_members gm
  WHERE (((gm.user_id)::text = (auth.uid())::text) AND (gm.can_send_messages = true) AND (NOT (EXISTS ( SELECT 1
           FROM public.group_bans gb
          WHERE ((gb.group_id = gm.group_id) AND (gb.user_id = gm.user_id) AND ((gb.expires_at IS NULL) OR (gb.expires_at > now()))))))))) AND ((sender_id)::text = (auth.uid())::text)));


--
-- Name: chat_messages Users can send personal messages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can send personal messages" ON public.chat_messages FOR INSERT WITH CHECK (((conversation_id IN ( SELECT chat_conversations.conversation_id
   FROM public.chat_conversations
  WHERE (((chat_conversations.user1_id)::text = (auth.uid())::text) OR ((chat_conversations.user2_id)::text = (auth.uid())::text)))) AND ((sender_id)::text = (auth.uid())::text)));


--
-- Name: chat_requests Users can send requests; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can send requests" ON public.chat_requests FOR INSERT WITH CHECK (((sender_id)::text = (auth.uid())::text));


--
-- Name: anonymous_identities Users can update own anonymous identities; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update own anonymous identities" ON public.anonymous_identities FOR UPDATE USING (((auth.uid())::text = (user_id)::text));


--
-- Name: user_blocks Users can update own blocks; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update own blocks" ON public.user_blocks FOR UPDATE USING (((blocker_id)::text = (auth.uid())::text)) WITH CHECK (((blocker_id)::text = (auth.uid())::text));


--
-- Name: chat_conversations Users can update own conversations; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update own conversations" ON public.chat_conversations FOR UPDATE USING ((((auth.uid())::text = (user1_id)::text) OR ((auth.uid())::text = (user2_id)::text)));


--
-- Name: media_uploads Users can update own media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update own media" ON public.media_uploads FOR UPDATE USING (((user_id)::text = (auth.uid())::text)) WITH CHECK (((user_id)::text = (auth.uid())::text));


--
-- Name: system_notifications Users can update own notifications; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update own notifications" ON public.system_notifications FOR UPDATE USING (((user_id)::text = (auth.uid())::text)) WITH CHECK (((user_id)::text = (auth.uid())::text));


--
-- Name: reports Users can update own pending reports; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update own pending reports" ON public.reports FOR UPDATE USING ((((reporter_user_id)::text = (auth.uid())::text) AND ((status)::text = 'pending'::text)));


--
-- Name: users Users can update own profile; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update own profile" ON public.users FOR UPDATE USING (((auth.uid())::text = (user_id)::text));


--
-- Name: message_status Users can update own status; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update own status" ON public.message_status FOR UPDATE USING (((user_id)::text = (auth.uid())::text)) WITH CHECK (((user_id)::text = (auth.uid())::text));


--
-- Name: media_uploads Users can upload media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can upload media" ON public.media_uploads FOR INSERT WITH CHECK (((user_id)::text = (auth.uid())::text));


--
-- Name: chat_messages Users can view group messages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view group messages" ON public.chat_messages FOR SELECT USING ((group_id IN ( SELECT group_members.group_id
   FROM public.group_members
  WHERE ((group_members.user_id)::text = (auth.uid())::text))));


--
-- Name: message_status Users can view message status; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view message status" ON public.message_status FOR SELECT USING ((((user_id)::text = (auth.uid())::text) OR (message_id IN ( SELECT chat_messages.message_id
   FROM public.chat_messages
  WHERE ((chat_messages.sender_id)::text = (auth.uid())::text)))));


--
-- Name: user_encryption_keys Users can view other public keys; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view other public keys" ON public.user_encryption_keys FOR SELECT USING (true);


--
-- Name: anonymous_identities Users can view own anonymous identities; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own anonymous identities" ON public.anonymous_identities FOR SELECT USING (((auth.uid())::text = (user_id)::text));


--
-- Name: group_bans Users can view own bans; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own bans" ON public.group_bans FOR SELECT USING (((auth.uid())::text = (user_id)::text));


--
-- Name: user_blocks Users can view own blocks; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own blocks" ON public.user_blocks FOR SELECT USING (((blocker_id)::text = (auth.uid())::text));


--
-- Name: chat_conversations Users can view own conversations; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own conversations" ON public.chat_conversations FOR SELECT USING ((((auth.uid())::text = (user1_id)::text) OR ((auth.uid())::text = (user2_id)::text)));


--
-- Name: chat_session_keys Users can view own encrypted keys; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own encrypted keys" ON public.chat_session_keys FOR SELECT USING (((encrypted_for_user_id)::text = (auth.uid())::text));


--
-- Name: group_invites Users can view own invites; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own invites" ON public.group_invites FOR SELECT USING (((auth.uid())::text = (invitee_id)::text));


--
-- Name: media_uploads Users can view own media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own media" ON public.media_uploads FOR SELECT USING (((user_id)::text = (auth.uid())::text));


--
-- Name: group_members Users can view own memberships; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own memberships" ON public.group_members FOR SELECT USING (((auth.uid())::text = (user_id)::text));


--
-- Name: system_notifications Users can view own notifications; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own notifications" ON public.system_notifications FOR SELECT USING (((user_id)::text = (auth.uid())::text));


--
-- Name: users Users can view own profile; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own profile" ON public.users FOR SELECT USING (((auth.uid())::text = (user_id)::text));


--
-- Name: user_encryption_keys Users can view own public key; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own public key" ON public.user_encryption_keys FOR SELECT USING (((user_id)::text = (auth.uid())::text));


--
-- Name: reports Users can view own reports; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own reports" ON public.reports FOR SELECT USING (((reporter_user_id)::text = (auth.uid())::text));


--
-- Name: chat_requests Users can view own requests; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own requests" ON public.chat_requests FOR SELECT USING ((((sender_id)::text = (auth.uid())::text) OR ((receiver_id)::text = (auth.uid())::text)));


--
-- Name: user_sessions Users can view own sessions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view own sessions" ON public.user_sessions FOR SELECT USING (((auth.uid())::text = (user_id)::text));


--
-- Name: chat_messages Users can view personal conversation messages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view personal conversation messages" ON public.chat_messages FOR SELECT USING ((conversation_id IN ( SELECT chat_conversations.conversation_id
   FROM public.chat_conversations
  WHERE (((chat_conversations.user1_id)::text = (auth.uid())::text) OR ((chat_conversations.user2_id)::text = (auth.uid())::text)))));


--
-- Name: anonymous_identities; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.anonymous_identities ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: chat_conversations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.chat_conversations ENABLE ROW LEVEL SECURITY;

--
-- Name: chat_messages; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.chat_messages ENABLE ROW LEVEL SECURITY;

--
-- Name: chat_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.chat_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: chat_session_keys; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.chat_session_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: group_bans; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.group_bans ENABLE ROW LEVEL SECURITY;

--
-- Name: group_invites; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.group_invites ENABLE ROW LEVEL SECURITY;

--
-- Name: group_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.group_members ENABLE ROW LEVEL SECURITY;

--
-- Name: groups; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.groups ENABLE ROW LEVEL SECURITY;

--
-- Name: media_uploads; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.media_uploads ENABLE ROW LEVEL SECURITY;

--
-- Name: message_status; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.message_status ENABLE ROW LEVEL SECURITY;

--
-- Name: polls; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.polls ENABLE ROW LEVEL SECURITY;

--
-- Name: reports; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reports ENABLE ROW LEVEL SECURITY;

--
-- Name: system_notifications; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.system_notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: user_blocks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_blocks ENABLE ROW LEVEL SECURITY;

--
-- Name: user_encryption_keys; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_encryption_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: user_password_resets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_password_resets ENABLE ROW LEVEL SECURITY;

--
-- Name: user_sessions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_sessions ENABLE ROW LEVEL SECURITY;

--
-- Name: user_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: user_verifications; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_verifications ENABLE ROW LEVEL SECURITY;

--
-- Name: users; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;

--
-- Name: votes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.votes ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION after_unblock_sync(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.after_unblock_sync() TO anon;
GRANT ALL ON FUNCTION public.after_unblock_sync() TO authenticated;
GRANT ALL ON FUNCTION public.after_unblock_sync() TO service_role;


--
-- Name: FUNCTION block_user(p_blocker_id uuid, p_blocked_id uuid, p_block_type character varying, p_expires_at timestamp with time zone, p_reason text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.block_user(p_blocker_id uuid, p_blocked_id uuid, p_block_type character varying, p_expires_at timestamp with time zone, p_reason text) TO anon;
GRANT ALL ON FUNCTION public.block_user(p_blocker_id uuid, p_blocked_id uuid, p_block_type character varying, p_expires_at timestamp with time zone, p_reason text) TO authenticated;
GRANT ALL ON FUNCTION public.block_user(p_blocker_id uuid, p_blocked_id uuid, p_block_type character varying, p_expires_at timestamp with time zone, p_reason text) TO service_role;


--
-- Name: FUNCTION can_chat(p_user1_id uuid, p_user2_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.can_chat(p_user1_id uuid, p_user2_id uuid) TO anon;
GRANT ALL ON FUNCTION public.can_chat(p_user1_id uuid, p_user2_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_chat(p_user1_id uuid, p_user2_id uuid) TO service_role;


--
-- Name: FUNCTION can_view_message(p_message_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.can_view_message(p_message_id uuid, p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.can_view_message(p_message_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_view_message(p_message_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION cast_vote(p_poll_id uuid, p_user_id uuid, p_vote_value boolean, p_anonymous_identity_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.cast_vote(p_poll_id uuid, p_user_id uuid, p_vote_value boolean, p_anonymous_identity_id uuid) TO anon;
GRANT ALL ON FUNCTION public.cast_vote(p_poll_id uuid, p_user_id uuid, p_vote_value boolean, p_anonymous_identity_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.cast_vote(p_poll_id uuid, p_user_id uuid, p_vote_value boolean, p_anonymous_identity_id uuid) TO service_role;


--
-- Name: FUNCTION check_and_expire_polls(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.check_and_expire_polls() TO anon;
GRANT ALL ON FUNCTION public.check_and_expire_polls() TO authenticated;
GRANT ALL ON FUNCTION public.check_and_expire_polls() TO service_role;


--
-- Name: FUNCTION complete_media_upload(p_media_id uuid, p_access_url text, p_thumbnail_url text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.complete_media_upload(p_media_id uuid, p_access_url text, p_thumbnail_url text) TO anon;
GRANT ALL ON FUNCTION public.complete_media_upload(p_media_id uuid, p_access_url text, p_thumbnail_url text) TO authenticated;
GRANT ALL ON FUNCTION public.complete_media_upload(p_media_id uuid, p_access_url text, p_thumbnail_url text) TO service_role;


--
-- Name: FUNCTION create_conversation_on_accept(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.create_conversation_on_accept() TO anon;
GRANT ALL ON FUNCTION public.create_conversation_on_accept() TO authenticated;
GRANT ALL ON FUNCTION public.create_conversation_on_accept() TO service_role;


--
-- Name: FUNCTION create_media_upload(p_user_id uuid, p_file_name character varying, p_file_type character varying, p_file_size bigint, p_conversation_id uuid, p_group_id uuid, p_message_id uuid, p_storage_path text, p_mime_type character varying, p_file_key_encrypted text, p_file_key_iv character varying); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.create_media_upload(p_user_id uuid, p_file_name character varying, p_file_type character varying, p_file_size bigint, p_conversation_id uuid, p_group_id uuid, p_message_id uuid, p_storage_path text, p_mime_type character varying, p_file_key_encrypted text, p_file_key_iv character varying) TO anon;
GRANT ALL ON FUNCTION public.create_media_upload(p_user_id uuid, p_file_name character varying, p_file_type character varying, p_file_size bigint, p_conversation_id uuid, p_group_id uuid, p_message_id uuid, p_storage_path text, p_mime_type character varying, p_file_key_encrypted text, p_file_key_iv character varying) TO authenticated;
GRANT ALL ON FUNCTION public.create_media_upload(p_user_id uuid, p_file_name character varying, p_file_type character varying, p_file_size bigint, p_conversation_id uuid, p_group_id uuid, p_message_id uuid, p_storage_path text, p_mime_type character varying, p_file_key_encrypted text, p_file_key_iv character varying) TO service_role;


--
-- Name: FUNCTION create_message_status_for_participants(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.create_message_status_for_participants() TO anon;
GRANT ALL ON FUNCTION public.create_message_status_for_participants() TO authenticated;
GRANT ALL ON FUNCTION public.create_message_status_for_participants() TO service_role;


--
-- Name: FUNCTION create_notification(p_user_id uuid, p_notification_type character varying, p_title character varying, p_body text, p_data jsonb, p_expires_in_days integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.create_notification(p_user_id uuid, p_notification_type character varying, p_title character varying, p_body text, p_data jsonb, p_expires_in_days integer) TO anon;
GRANT ALL ON FUNCTION public.create_notification(p_user_id uuid, p_notification_type character varying, p_title character varying, p_body text, p_data jsonb, p_expires_in_days integer) TO authenticated;
GRANT ALL ON FUNCTION public.create_notification(p_user_id uuid, p_notification_type character varying, p_title character varying, p_body text, p_data jsonb, p_expires_in_days integer) TO service_role;


--
-- Name: FUNCTION create_poll(p_group_id uuid, p_created_by uuid, p_target_user_id uuid, p_poll_type character varying, p_title character varying, p_description text, p_duration_hours integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.create_poll(p_group_id uuid, p_created_by uuid, p_target_user_id uuid, p_poll_type character varying, p_title character varying, p_description text, p_duration_hours integer) TO anon;
GRANT ALL ON FUNCTION public.create_poll(p_group_id uuid, p_created_by uuid, p_target_user_id uuid, p_poll_type character varying, p_title character varying, p_description text, p_duration_hours integer) TO authenticated;
GRANT ALL ON FUNCTION public.create_poll(p_group_id uuid, p_created_by uuid, p_target_user_id uuid, p_poll_type character varying, p_title character varying, p_description text, p_duration_hours integer) TO service_role;


--
-- Name: FUNCTION create_report(p_reporter_user_id uuid, p_report_type character varying, p_description text, p_reported_user_id uuid, p_reported_group_id uuid, p_reported_message_id uuid, p_evidence_urls text[]); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.create_report(p_reporter_user_id uuid, p_report_type character varying, p_description text, p_reported_user_id uuid, p_reported_group_id uuid, p_reported_message_id uuid, p_evidence_urls text[]) TO anon;
GRANT ALL ON FUNCTION public.create_report(p_reporter_user_id uuid, p_report_type character varying, p_description text, p_reported_user_id uuid, p_reported_group_id uuid, p_reported_message_id uuid, p_evidence_urls text[]) TO authenticated;
GRANT ALL ON FUNCTION public.create_report(p_reporter_user_id uuid, p_report_type character varying, p_description text, p_reported_user_id uuid, p_reported_group_id uuid, p_reported_message_id uuid, p_evidence_urls text[]) TO service_role;


--
-- Name: FUNCTION delete_expired_media(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.delete_expired_media() TO anon;
GRANT ALL ON FUNCTION public.delete_expired_media() TO authenticated;
GRANT ALL ON FUNCTION public.delete_expired_media() TO service_role;


--
-- Name: FUNCTION enforce_single_active_key(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.enforce_single_active_key() TO anon;
GRANT ALL ON FUNCTION public.enforce_single_active_key() TO authenticated;
GRANT ALL ON FUNCTION public.enforce_single_active_key() TO service_role;


--
-- Name: FUNCTION expire_old_notifications(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.expire_old_notifications() TO anon;
GRANT ALL ON FUNCTION public.expire_old_notifications() TO authenticated;
GRANT ALL ON FUNCTION public.expire_old_notifications() TO service_role;


--
-- Name: FUNCTION expire_old_requests(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.expire_old_requests() TO anon;
GRANT ALL ON FUNCTION public.expire_old_requests() TO authenticated;
GRANT ALL ON FUNCTION public.expire_old_requests() TO service_role;


--
-- Name: FUNCTION fn_execute_passed_poll(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.fn_execute_passed_poll() TO anon;
GRANT ALL ON FUNCTION public.fn_execute_passed_poll() TO authenticated;
GRANT ALL ON FUNCTION public.fn_execute_passed_poll() TO service_role;


--
-- Name: FUNCTION fn_update_poll_stats(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.fn_update_poll_stats() TO anon;
GRANT ALL ON FUNCTION public.fn_update_poll_stats() TO authenticated;
GRANT ALL ON FUNCTION public.fn_update_poll_stats() TO service_role;


--
-- Name: FUNCTION generate_anonymous_string(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.generate_anonymous_string() TO anon;
GRANT ALL ON FUNCTION public.generate_anonymous_string() TO authenticated;
GRANT ALL ON FUNCTION public.generate_anonymous_string() TO service_role;


--
-- Name: FUNCTION generate_signed_url(p_media_id uuid, p_user_id uuid, p_expires_in_minutes integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.generate_signed_url(p_media_id uuid, p_user_id uuid, p_expires_in_minutes integer) TO anon;
GRANT ALL ON FUNCTION public.generate_signed_url(p_media_id uuid, p_user_id uuid, p_expires_in_minutes integer) TO authenticated;
GRANT ALL ON FUNCTION public.generate_signed_url(p_media_id uuid, p_user_id uuid, p_expires_in_minutes integer) TO service_role;


--
-- Name: FUNCTION get_active_polls(p_group_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_active_polls(p_group_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_active_polls(p_group_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_active_polls(p_group_id uuid) TO service_role;


--
-- Name: FUNCTION get_audit_logs(p_start_date timestamp with time zone, p_end_date timestamp with time zone, p_user_id uuid, p_action_type character varying, p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_audit_logs(p_start_date timestamp with time zone, p_end_date timestamp with time zone, p_user_id uuid, p_action_type character varying, p_limit integer, p_offset integer) TO anon;
GRANT ALL ON FUNCTION public.get_audit_logs(p_start_date timestamp with time zone, p_end_date timestamp with time zone, p_user_id uuid, p_action_type character varying, p_limit integer, p_offset integer) TO authenticated;
GRANT ALL ON FUNCTION public.get_audit_logs(p_start_date timestamp with time zone, p_end_date timestamp with time zone, p_user_id uuid, p_action_type character varying, p_limit integer, p_offset integer) TO service_role;


--
-- Name: FUNCTION get_conversation_key(p_conversation_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_conversation_key(p_conversation_id uuid, p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_conversation_key(p_conversation_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_conversation_key(p_conversation_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION get_conversation_media(p_conversation_id uuid, p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_conversation_media(p_conversation_id uuid, p_limit integer, p_offset integer) TO anon;
GRANT ALL ON FUNCTION public.get_conversation_media(p_conversation_id uuid, p_limit integer, p_offset integer) TO authenticated;
GRANT ALL ON FUNCTION public.get_conversation_media(p_conversation_id uuid, p_limit integer, p_offset integer) TO service_role;


--
-- Name: FUNCTION get_conversation_messages(p_conversation_id uuid, p_limit integer, p_before timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_conversation_messages(p_conversation_id uuid, p_limit integer, p_before timestamp with time zone) TO anon;
GRANT ALL ON FUNCTION public.get_conversation_messages(p_conversation_id uuid, p_limit integer, p_before timestamp with time zone) TO authenticated;
GRANT ALL ON FUNCTION public.get_conversation_messages(p_conversation_id uuid, p_limit integer, p_before timestamp with time zone) TO service_role;


--
-- Name: FUNCTION get_group_key(p_group_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_group_key(p_group_id uuid, p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_group_key(p_group_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_group_key(p_group_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION get_group_media(p_group_id uuid, p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_group_media(p_group_id uuid, p_limit integer, p_offset integer) TO anon;
GRANT ALL ON FUNCTION public.get_group_media(p_group_id uuid, p_limit integer, p_offset integer) TO authenticated;
GRANT ALL ON FUNCTION public.get_group_media(p_group_id uuid, p_limit integer, p_offset integer) TO service_role;


--
-- Name: FUNCTION get_group_member_count(p_group_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_group_member_count(p_group_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_group_member_count(p_group_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_group_member_count(p_group_id uuid) TO service_role;


--
-- Name: FUNCTION get_group_messages(p_group_id uuid, p_limit integer, p_before timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_group_messages(p_group_id uuid, p_limit integer, p_before timestamp with time zone) TO anon;
GRANT ALL ON FUNCTION public.get_group_messages(p_group_id uuid, p_limit integer, p_before timestamp with time zone) TO authenticated;
GRANT ALL ON FUNCTION public.get_group_messages(p_group_id uuid, p_limit integer, p_before timestamp with time zone) TO service_role;


--
-- Name: FUNCTION get_message_reaction_counts(msg_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_message_reaction_counts(msg_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_message_reaction_counts(msg_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_message_reaction_counts(msg_id uuid) TO service_role;


--
-- Name: FUNCTION get_message_read_status(p_message_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_message_read_status(p_message_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_message_read_status(p_message_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_message_read_status(p_message_id uuid) TO service_role;


--
-- Name: FUNCTION get_next_admin_candidate(p_group_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_next_admin_candidate(p_group_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_next_admin_candidate(p_group_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_next_admin_candidate(p_group_id uuid) TO service_role;


--
-- Name: FUNCTION get_or_create_conversation(p_user1_id uuid, p_user2_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_or_create_conversation(p_user1_id uuid, p_user2_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_or_create_conversation(p_user1_id uuid, p_user2_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_or_create_conversation(p_user1_id uuid, p_user2_id uuid) TO service_role;


--
-- Name: FUNCTION get_pending_requests(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_pending_requests(p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_pending_requests(p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_pending_requests(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION get_poll_results(p_poll_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_poll_results(p_poll_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_poll_results(p_poll_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_poll_results(p_poll_id uuid) TO service_role;


--
-- Name: FUNCTION get_unread_notification_count(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_unread_notification_count(p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_unread_notification_count(p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_unread_notification_count(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION get_user_media(p_user_id uuid, p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_user_media(p_user_id uuid, p_limit integer, p_offset integer) TO anon;
GRANT ALL ON FUNCTION public.get_user_media(p_user_id uuid, p_limit integer, p_offset integer) TO authenticated;
GRANT ALL ON FUNCTION public.get_user_media(p_user_id uuid, p_limit integer, p_offset integer) TO service_role;


--
-- Name: FUNCTION get_user_notifications(p_user_id uuid, p_unread_only boolean, p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_user_notifications(p_user_id uuid, p_unread_only boolean, p_limit integer, p_offset integer) TO anon;
GRANT ALL ON FUNCTION public.get_user_notifications(p_user_id uuid, p_unread_only boolean, p_limit integer, p_offset integer) TO authenticated;
GRANT ALL ON FUNCTION public.get_user_notifications(p_user_id uuid, p_unread_only boolean, p_limit integer, p_offset integer) TO service_role;


--
-- Name: FUNCTION get_user_public_key(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_user_public_key(p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_user_public_key(p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_user_public_key(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION get_user_reports(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_user_reports(p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_user_reports(p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_user_reports(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION get_users_public_keys(p_user_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.get_users_public_keys(p_user_ids uuid[]) TO anon;
GRANT ALL ON FUNCTION public.get_users_public_keys(p_user_ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.get_users_public_keys(p_user_ids uuid[]) TO service_role;


--
-- Name: FUNCTION has_chat_key(p_user_id uuid, p_conversation_id uuid, p_group_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.has_chat_key(p_user_id uuid, p_conversation_id uuid, p_group_id uuid) TO anon;
GRANT ALL ON FUNCTION public.has_chat_key(p_user_id uuid, p_conversation_id uuid, p_group_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.has_chat_key(p_user_id uuid, p_conversation_id uuid, p_group_id uuid) TO service_role;


--
-- Name: FUNCTION has_user_reacted(msg_id uuid, usr_id uuid, reaction_emoji character varying); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.has_user_reacted(msg_id uuid, usr_id uuid, reaction_emoji character varying) TO anon;
GRANT ALL ON FUNCTION public.has_user_reacted(msg_id uuid, usr_id uuid, reaction_emoji character varying) TO authenticated;
GRANT ALL ON FUNCTION public.has_user_reacted(msg_id uuid, usr_id uuid, reaction_emoji character varying) TO service_role;


--
-- Name: FUNCTION is_group_member(p_group_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_group_member(p_group_id uuid, p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.is_group_member(p_group_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.is_group_member(p_group_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION is_user_banned(p_group_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_user_banned(p_group_id uuid, p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.is_user_banned(p_group_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.is_user_banned(p_group_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION is_user_blocked(p_blocker_id uuid, p_blocked_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_user_blocked(p_blocker_id uuid, p_blocked_id uuid) TO anon;
GRANT ALL ON FUNCTION public.is_user_blocked(p_blocker_id uuid, p_blocked_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.is_user_blocked(p_blocker_id uuid, p_blocked_id uuid) TO service_role;


--
-- Name: FUNCTION log_audit_event(p_user_id uuid, p_action_type character varying, p_entity_type character varying, p_entity_id uuid, p_old_values jsonb, p_new_values jsonb, p_ip_address inet, p_user_agent text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.log_audit_event(p_user_id uuid, p_action_type character varying, p_entity_type character varying, p_entity_id uuid, p_old_values jsonb, p_new_values jsonb, p_ip_address inet, p_user_agent text) TO anon;
GRANT ALL ON FUNCTION public.log_audit_event(p_user_id uuid, p_action_type character varying, p_entity_type character varying, p_entity_id uuid, p_old_values jsonb, p_new_values jsonb, p_ip_address inet, p_user_agent text) TO authenticated;
GRANT ALL ON FUNCTION public.log_audit_event(p_user_id uuid, p_action_type character varying, p_entity_type character varying, p_entity_id uuid, p_old_values jsonb, p_new_values jsonb, p_ip_address inet, p_user_agent text) TO service_role;


--
-- Name: FUNCTION log_user_action(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.log_user_action() TO anon;
GRANT ALL ON FUNCTION public.log_user_action() TO authenticated;
GRANT ALL ON FUNCTION public.log_user_action() TO service_role;


--
-- Name: FUNCTION manage_poll_lifecycle(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.manage_poll_lifecycle() TO anon;
GRANT ALL ON FUNCTION public.manage_poll_lifecycle() TO authenticated;
GRANT ALL ON FUNCTION public.manage_poll_lifecycle() TO service_role;


--
-- Name: FUNCTION mark_all_notifications_as_read(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.mark_all_notifications_as_read(p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.mark_all_notifications_as_read(p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.mark_all_notifications_as_read(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION mark_message_as_delivered(p_message_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.mark_message_as_delivered(p_message_id uuid, p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.mark_message_as_delivered(p_message_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.mark_message_as_delivered(p_message_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION mark_message_as_read(p_message_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.mark_message_as_read(p_message_id uuid, p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.mark_message_as_read(p_message_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.mark_message_as_read(p_message_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION mark_notification_as_read(p_notification_id uuid, p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.mark_notification_as_read(p_notification_id uuid, p_user_id uuid) TO anon;
GRANT ALL ON FUNCTION public.mark_notification_as_read(p_notification_id uuid, p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.mark_notification_as_read(p_notification_id uuid, p_user_id uuid) TO service_role;


--
-- Name: FUNCTION promote_random_admin_on_empty(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.promote_random_admin_on_empty() TO anon;
GRANT ALL ON FUNCTION public.promote_random_admin_on_empty() TO authenticated;
GRANT ALL ON FUNCTION public.promote_random_admin_on_empty() TO service_role;


--
-- Name: FUNCTION resolve_report(p_report_id uuid, p_resolved_by uuid, p_status character varying, p_resolution_notes text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.resolve_report(p_report_id uuid, p_resolved_by uuid, p_status character varying, p_resolution_notes text) TO anon;
GRANT ALL ON FUNCTION public.resolve_report(p_report_id uuid, p_resolved_by uuid, p_status character varying, p_resolution_notes text) TO authenticated;
GRANT ALL ON FUNCTION public.resolve_report(p_report_id uuid, p_resolved_by uuid, p_status character varying, p_resolution_notes text) TO service_role;


--
-- Name: FUNCTION rotate_group_keys(p_group_id uuid, p_new_keys_data jsonb); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.rotate_group_keys(p_group_id uuid, p_new_keys_data jsonb) TO anon;
GRANT ALL ON FUNCTION public.rotate_group_keys(p_group_id uuid, p_new_keys_data jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.rotate_group_keys(p_group_id uuid, p_new_keys_data jsonb) TO service_role;


--
-- Name: FUNCTION send_chat_request(p_sender_id uuid, p_receiver_id uuid, p_request_type character varying, p_anonymous_identity_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.send_chat_request(p_sender_id uuid, p_receiver_id uuid, p_request_type character varying, p_anonymous_identity_id uuid) TO anon;
GRANT ALL ON FUNCTION public.send_chat_request(p_sender_id uuid, p_receiver_id uuid, p_request_type character varying, p_anonymous_identity_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.send_chat_request(p_sender_id uuid, p_receiver_id uuid, p_request_type character varying, p_anonymous_identity_id uuid) TO service_role;


--
-- Name: FUNCTION set_conversation_keys(p_conversation_id uuid, p_user1_id uuid, p_user1_key_encrypted text, p_user1_key_iv character varying, p_user2_id uuid, p_user2_key_encrypted text, p_user2_key_iv character varying, p_key_version integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_conversation_keys(p_conversation_id uuid, p_user1_id uuid, p_user1_key_encrypted text, p_user1_key_iv character varying, p_user2_id uuid, p_user2_key_encrypted text, p_user2_key_iv character varying, p_key_version integer) TO anon;
GRANT ALL ON FUNCTION public.set_conversation_keys(p_conversation_id uuid, p_user1_id uuid, p_user1_key_encrypted text, p_user1_key_iv character varying, p_user2_id uuid, p_user2_key_encrypted text, p_user2_key_iv character varying, p_key_version integer) TO authenticated;
GRANT ALL ON FUNCTION public.set_conversation_keys(p_conversation_id uuid, p_user1_id uuid, p_user1_key_encrypted text, p_user1_key_iv character varying, p_user2_id uuid, p_user2_key_encrypted text, p_user2_key_iv character varying, p_key_version integer) TO service_role;


--
-- Name: FUNCTION set_group_keys(p_group_id uuid, p_keys_data jsonb); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_group_keys(p_group_id uuid, p_keys_data jsonb) TO anon;
GRANT ALL ON FUNCTION public.set_group_keys(p_group_id uuid, p_keys_data jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.set_group_keys(p_group_id uuid, p_keys_data jsonb) TO service_role;


--
-- Name: FUNCTION set_user_public_key(p_user_id uuid, p_public_key text, p_key_version integer); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_user_public_key(p_user_id uuid, p_public_key text, p_key_version integer) TO anon;
GRANT ALL ON FUNCTION public.set_user_public_key(p_user_id uuid, p_public_key text, p_key_version integer) TO authenticated;
GRANT ALL ON FUNCTION public.set_user_public_key(p_user_id uuid, p_public_key text, p_key_version integer) TO service_role;


--
-- Name: FUNCTION unblock_expired_users(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.unblock_expired_users() TO anon;
GRANT ALL ON FUNCTION public.unblock_expired_users() TO authenticated;
GRANT ALL ON FUNCTION public.unblock_expired_users() TO service_role;


--
-- Name: FUNCTION unblock_user(p_blocker_id uuid, p_blocked_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.unblock_user(p_blocker_id uuid, p_blocked_id uuid) TO anon;
GRANT ALL ON FUNCTION public.unblock_user(p_blocker_id uuid, p_blocked_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.unblock_user(p_blocker_id uuid, p_blocked_id uuid) TO service_role;


--
-- Name: FUNCTION update_conversation_last_message(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.update_conversation_last_message() TO anon;
GRANT ALL ON FUNCTION public.update_conversation_last_message() TO authenticated;
GRANT ALL ON FUNCTION public.update_conversation_last_message() TO service_role;


--
-- Name: FUNCTION update_delivery_status(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.update_delivery_status() TO anon;
GRANT ALL ON FUNCTION public.update_delivery_status() TO authenticated;
GRANT ALL ON FUNCTION public.update_delivery_status() TO service_role;


--
-- Name: FUNCTION update_group_last_activity(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.update_group_last_activity() TO anon;
GRANT ALL ON FUNCTION public.update_group_last_activity() TO authenticated;
GRANT ALL ON FUNCTION public.update_group_last_activity() TO service_role;


--
-- Name: FUNCTION update_member_permissions(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.update_member_permissions() TO anon;
GRANT ALL ON FUNCTION public.update_member_permissions() TO authenticated;
GRANT ALL ON FUNCTION public.update_member_permissions() TO service_role;


--
-- Name: FUNCTION update_message_edited_at(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.update_message_edited_at() TO anon;
GRANT ALL ON FUNCTION public.update_message_edited_at() TO authenticated;
GRANT ALL ON FUNCTION public.update_message_edited_at() TO service_role;


--
-- Name: FUNCTION update_updated_at_column(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.update_updated_at_column() TO anon;
GRANT ALL ON FUNCTION public.update_updated_at_column() TO authenticated;
GRANT ALL ON FUNCTION public.update_updated_at_column() TO service_role;


--
-- Name: FUNCTION validate_chat_session_key(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.validate_chat_session_key() TO anon;
GRANT ALL ON FUNCTION public.validate_chat_session_key() TO authenticated;
GRANT ALL ON FUNCTION public.validate_chat_session_key() TO service_role;


--
-- Name: FUNCTION validate_file_size(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.validate_file_size() TO anon;
GRANT ALL ON FUNCTION public.validate_file_size() TO authenticated;
GRANT ALL ON FUNCTION public.validate_file_size() TO service_role;


--
-- Name: TABLE group_bans; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.group_bans TO anon;
GRANT ALL ON TABLE public.group_bans TO authenticated;
GRANT ALL ON TABLE public.group_bans TO service_role;


--
-- Name: TABLE active_group_bans; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.active_group_bans TO anon;
GRANT ALL ON TABLE public.active_group_bans TO authenticated;
GRANT ALL ON TABLE public.active_group_bans TO service_role;


--
-- Name: TABLE anonymous_identities; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.anonymous_identities TO anon;
GRANT ALL ON TABLE public.anonymous_identities TO authenticated;
GRANT ALL ON TABLE public.anonymous_identities TO service_role;


--
-- Name: TABLE audit_logs; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.audit_logs TO anon;
GRANT ALL ON TABLE public.audit_logs TO authenticated;
GRANT ALL ON TABLE public.audit_logs TO service_role;


--
-- Name: TABLE chat_conversations; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.chat_conversations TO anon;
GRANT ALL ON TABLE public.chat_conversations TO authenticated;
GRANT ALL ON TABLE public.chat_conversations TO service_role;


--
-- Name: TABLE chat_messages; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.chat_messages TO anon;
GRANT ALL ON TABLE public.chat_messages TO authenticated;
GRANT ALL ON TABLE public.chat_messages TO service_role;


--
-- Name: TABLE chat_requests; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.chat_requests TO anon;
GRANT ALL ON TABLE public.chat_requests TO authenticated;
GRANT ALL ON TABLE public.chat_requests TO service_role;


--
-- Name: TABLE chat_session_keys; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.chat_session_keys TO anon;
GRANT ALL ON TABLE public.chat_session_keys TO authenticated;
GRANT ALL ON TABLE public.chat_session_keys TO service_role;


--
-- Name: TABLE group_invites; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.group_invites TO anon;
GRANT ALL ON TABLE public.group_invites TO authenticated;
GRANT ALL ON TABLE public.group_invites TO service_role;


--
-- Name: TABLE group_members; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.group_members TO anon;
GRANT ALL ON TABLE public.group_members TO authenticated;
GRANT ALL ON TABLE public.group_members TO service_role;


--
-- Name: TABLE group_session_keys; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.group_session_keys TO anon;
GRANT ALL ON TABLE public.group_session_keys TO authenticated;
GRANT ALL ON TABLE public.group_session_keys TO service_role;


--
-- Name: TABLE groups; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.groups TO anon;
GRANT ALL ON TABLE public.groups TO authenticated;
GRANT ALL ON TABLE public.groups TO service_role;


--
-- Name: TABLE groups_with_member_count; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.groups_with_member_count TO anon;
GRANT ALL ON TABLE public.groups_with_member_count TO authenticated;
GRANT ALL ON TABLE public.groups_with_member_count TO service_role;


--
-- Name: TABLE media_uploads; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.media_uploads TO anon;
GRANT ALL ON TABLE public.media_uploads TO authenticated;
GRANT ALL ON TABLE public.media_uploads TO service_role;


--
-- Name: TABLE message_edit_history; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.message_edit_history TO anon;
GRANT ALL ON TABLE public.message_edit_history TO authenticated;
GRANT ALL ON TABLE public.message_edit_history TO service_role;


--
-- Name: TABLE message_reactions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.message_reactions TO anon;
GRANT ALL ON TABLE public.message_reactions TO authenticated;
GRANT ALL ON TABLE public.message_reactions TO service_role;


--
-- Name: TABLE message_status; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.message_status TO anon;
GRANT ALL ON TABLE public.message_status TO authenticated;
GRANT ALL ON TABLE public.message_status TO service_role;


--
-- Name: TABLE poll_options; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.poll_options TO anon;
GRANT ALL ON TABLE public.poll_options TO authenticated;
GRANT ALL ON TABLE public.poll_options TO service_role;


--
-- Name: TABLE polls; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.polls TO anon;
GRANT ALL ON TABLE public.polls TO authenticated;
GRANT ALL ON TABLE public.polls TO service_role;


--
-- Name: TABLE reports; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.reports TO anon;
GRANT ALL ON TABLE public.reports TO authenticated;
GRANT ALL ON TABLE public.reports TO service_role;


--
-- Name: TABLE system_notifications; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.system_notifications TO anon;
GRANT ALL ON TABLE public.system_notifications TO authenticated;
GRANT ALL ON TABLE public.system_notifications TO service_role;


--
-- Name: TABLE user_blocks; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.user_blocks TO anon;
GRANT ALL ON TABLE public.user_blocks TO authenticated;
GRANT ALL ON TABLE public.user_blocks TO service_role;


--
-- Name: TABLE user_encryption_keys; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.user_encryption_keys TO anon;
GRANT ALL ON TABLE public.user_encryption_keys TO authenticated;
GRANT ALL ON TABLE public.user_encryption_keys TO service_role;


--
-- Name: TABLE user_password_resets; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.user_password_resets TO anon;
GRANT ALL ON TABLE public.user_password_resets TO authenticated;
GRANT ALL ON TABLE public.user_password_resets TO service_role;


--
-- Name: TABLE user_sessions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.user_sessions TO anon;
GRANT ALL ON TABLE public.user_sessions TO authenticated;
GRANT ALL ON TABLE public.user_sessions TO service_role;


--
-- Name: TABLE user_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.user_settings TO anon;
GRANT ALL ON TABLE public.user_settings TO authenticated;
GRANT ALL ON TABLE public.user_settings TO service_role;


--
-- Name: TABLE user_verifications; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.user_verifications TO anon;
GRANT ALL ON TABLE public.user_verifications TO authenticated;
GRANT ALL ON TABLE public.user_verifications TO service_role;


--
-- Name: TABLE users; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.users TO anon;
GRANT ALL ON TABLE public.users TO authenticated;
GRANT ALL ON TABLE public.users TO service_role;


--
-- Name: TABLE votes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.votes TO anon;
GRANT ALL ON TABLE public.votes TO authenticated;
GRANT ALL ON TABLE public.votes TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--



--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--



--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--



--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--



--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--



--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--



--
-- PostgreSQL database dump complete
--



-- ===== Added for the new project =====
-- Row-level security on the 4 tables the old database left open to the
-- public anon key. The backend connects as the table owner, so it is unaffected.
ALTER TABLE public.group_session_keys   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.message_edit_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.message_reactions    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.poll_options         ENABLE ROW LEVEL SECURITY;

-- Scheduled job from the old database: expire polls every 10 minutes.
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;
SELECT cron.schedule(
  'expire_polls_every_10_minute',
  '*/10 * * * *',
  $$UPDATE public.polls SET status = 'expired' WHERE status = 'active' AND expires_at <= NOW();$$
);
