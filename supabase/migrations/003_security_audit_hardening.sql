-- ============================================================================
-- SPY STATION — SECURITY AUDIT HARDENING MIGRATION (003)
-- Covers:
--   1. Safe image URL validation (blocks javascript:, data:text/html, SVG XSS)
--   2. Trigger guards on rooms & room_players (blocks direct REST tampering)
--   3. Host-only room transfer RPC (transfer_room_host)
--   4. Hardened RLS policies (room_clues RPC-only, room_votes integrity,
--      room_players approval/capacity, voice membership, invite membership)
--   5. Rate-limiting triggers on chat tables & friend_requests
--   6. Timing/state anti-cheat guards on RPCs (start_room_match,
--      reset_room_to_lobby, advance_room_turn, resolve_room_votes,
--      submit_spy_last_chance_guess, join_room_safe, accept_join_request)
--   7. Re-applied SECURITY DEFINER EXECUTE permission lockdown
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. SAFE IMAGE URL HELPER
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_safe_image_url(p_url TEXT)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
  SELECT COALESCE(p_url, '') = ''
    OR length(p_url) <= 2000000 AND (
      p_url ~* '^https?://'
      OR p_url ~* '^data:image/(png|jpeg|jpg|webp|gif);base64,[A-Za-z0-9+/=]+$'
    );
$$;

-- Enforce safe URLs via trigger (non-destructive for existing rows)
CREATE OR REPLACE FUNCTION public.guard_safe_avatar_url()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_TABLE_NAME = 'custom_categories' THEN
    IF NOT public.is_safe_image_url(NEW.image_url) THEN
      RAISE EXCEPTION 'Invalid image URL scheme';
    END IF;
    NEW.name := trim(COALESCE(NEW.name, ''));
  ELSIF TG_TABLE_NAME = 'room_invites' THEN
    IF NOT public.is_safe_image_url(NEW.from_avatar) THEN
      RAISE EXCEPTION 'Invalid avatar URL scheme';
    END IF;
  ELSE
    IF NOT public.is_safe_image_url(NEW.avatar) THEN
      RAISE EXCEPTION 'Invalid avatar URL scheme';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_safe_url_profiles ON public.profiles;
CREATE TRIGGER trg_safe_url_profiles
  BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_safe_avatar_url();

DROP TRIGGER IF EXISTS trg_safe_url_custom_categories ON public.custom_categories;
CREATE TRIGGER trg_safe_url_custom_categories
  BEFORE INSERT OR UPDATE ON public.custom_categories
  FOR EACH ROW EXECUTE FUNCTION public.guard_safe_avatar_url();

DROP TRIGGER IF EXISTS trg_safe_url_room_players ON public.room_players;
CREATE TRIGGER trg_safe_url_room_players
  BEFORE INSERT OR UPDATE ON public.room_players
  FOR EACH ROW EXECUTE FUNCTION public.guard_safe_avatar_url();

DROP TRIGGER IF EXISTS trg_safe_url_join_requests ON public.join_requests;
CREATE TRIGGER trg_safe_url_join_requests
  BEFORE INSERT OR UPDATE ON public.join_requests
  FOR EACH ROW EXECUTE FUNCTION public.guard_safe_avatar_url();

DROP TRIGGER IF EXISTS trg_safe_url_room_invites ON public.room_invites;
CREATE TRIGGER trg_safe_url_room_invites
  BEFORE INSERT OR UPDATE ON public.room_invites
  FOR EACH ROW EXECUTE FUNCTION public.guard_safe_avatar_url();

-- ----------------------------------------------------------------------------
-- 2. ROOMS & ROOM_PLAYERS ANTI-TAMPERING TRIGGERS
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_room_mutations()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_open_count INTEGER;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF current_setting('app.allow_room_rpc', true) IS DISTINCT FROM '1' THEN
      -- Prevent forging an already-started / gameover room on INSERT
      IF NEW.status <> 'waiting'
         OR NEW.round_num <> 1
         OR NEW.turn_index <> 0
         OR NEW.winner_team IS NOT NULL
         OR NEW.revealed_word IS NOT NULL
         OR NEW.revealed_word_ar IS NOT NULL
         OR NEW.revealed_chameleon_word IS NOT NULL
         OR NEW.revealed_chameleon_word_ar IS NOT NULL
         OR NEW.revealed_spies IS NOT NULL
         OR NEW.final_players IS NOT NULL
         OR NEW.ejection_event IS NOT NULL
         OR NEW.spy_guess_candidate_uid IS NOT NULL
         OR NEW.spy_guess_options IS NOT NULL
         OR NEW.blackout_active = true
         OR array_length(NEW.invited_players, 1) IS NOT NULL
         OR array_length(NEW.turn_order, 1) IS NOT NULL THEN
        RAISE EXCEPTION 'Invalid initial room state';
      END IF;

      -- Limit open waiting rooms per host to prevent DB flooding
      SELECT count(*)::integer INTO v_open_count
      FROM public.rooms
      WHERE host_uid = NEW.host_uid AND status = 'waiting';
      IF v_open_count >= 5 THEN
        RAISE EXCEPTION 'Too many active waiting rooms';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE: only server RPCs may mutate authoritative game state columns
  IF current_setting('app.allow_room_rpc', true) IS DISTINCT FROM '1' THEN
    IF NEW.host_uid IS DISTINCT FROM OLD.host_uid
       OR NEW.original_host_uid IS DISTINCT FROM OLD.original_host_uid
       OR NEW.status IS DISTINCT FROM OLD.status
       OR NEW.is_quick_match IS DISTINCT FROM OLD.is_quick_match
       OR NEW.round_num IS DISTINCT FROM OLD.round_num
       OR NEW.turn_order IS DISTINCT FROM OLD.turn_order
       OR NEW.turn_index IS DISTINCT FROM OLD.turn_index
       OR NEW.turn_time_left IS DISTINCT FROM OLD.turn_time_left
       OR NEW.turn_ends_at IS DISTINCT FROM OLD.turn_ends_at
       OR NEW.turn_grace_until IS DISTINCT FROM OLD.turn_grace_until
       OR NEW.completed_turns_this_round IS DISTINCT FROM OLD.completed_turns_this_round
       OR NEW.vote_ends_at IS DISTINCT FROM OLD.vote_ends_at
       OR NEW.spy_guess_candidate_uid IS DISTINCT FROM OLD.spy_guess_candidate_uid
       OR NEW.spy_guess_options IS DISTINCT FROM OLD.spy_guess_options
       OR NEW.spy_guess_ends_at IS DISTINCT FROM OLD.spy_guess_ends_at
       OR NEW.spy_guess_result IS DISTINCT FROM OLD.spy_guess_result
       OR NEW.winner_team IS DISTINCT FROM OLD.winner_team
       OR NEW.active_word_category IS DISTINCT FROM OLD.active_word_category
       OR NEW.active_custom_category_id IS DISTINCT FROM OLD.active_custom_category_id
       OR NEW.custom_category_words IS DISTINCT FROM OLD.custom_category_words
       OR NEW.active_custom_category_name IS DISTINCT FROM OLD.active_custom_category_name
       OR NEW.active_custom_category_image IS DISTINCT FROM OLD.active_custom_category_image
       OR NEW.revealed_word IS DISTINCT FROM OLD.revealed_word
       OR NEW.revealed_word_ar IS DISTINCT FROM OLD.revealed_word_ar
       OR NEW.revealed_chameleon_word IS DISTINCT FROM OLD.revealed_chameleon_word
       OR NEW.revealed_chameleon_word_ar IS DISTINCT FROM OLD.revealed_chameleon_word_ar
       OR NEW.revealed_spies IS DISTINCT FROM OLD.revealed_spies
       OR NEW.final_players IS DISTINCT FROM OLD.final_players
       OR NEW.invited_players IS DISTINCT FROM OLD.invited_players
       OR NEW.ejection_event IS DISTINCT FROM OLD.ejection_event
       OR NEW.ejection_ends_at IS DISTINCT FROM OLD.ejection_ends_at
       OR NEW.announcement IS DISTINCT FROM OLD.announcement
       OR NEW.blackout_active IS DISTINCT FROM OLD.blackout_active
       OR NEW.blackout_ends_at IS DISTINCT FROM OLD.blackout_ends_at
       OR NEW.last_blackout_round IS DISTINCT FROM OLD.last_blackout_round THEN
      RAISE EXCEPTION 'Game state fields can only be updated via server RPCs';
    END IF;

    -- Allow updating host_name any time (profile rename); restrict config edits to waiting lobby
    IF OLD.status <> 'waiting' AND (
      NEW.visibility IS DISTINCT FROM OLD.visibility
      OR NEW.categories IS DISTINCT FROM OLD.categories
      OR NEW.custom_category_ids IS DISTINCT FROM OLD.custom_category_ids
      OR NEW.custom_category_snapshot IS DISTINCT FROM OLD.custom_category_snapshot
      OR NEW.game_mode IS DISTINCT FROM OLD.game_mode
      OR NEW.max_players IS DISTINCT FROM OLD.max_players
      OR NEW.spy_count IS DISTINCT FROM OLD.spy_count
      OR NEW.turn_seconds IS DISTINCT FROM OLD.turn_seconds
      OR NEW.allow_spy_last_chance IS DISTINCT FROM OLD.allow_spy_last_chance
    ) THEN
      RAISE EXCEPTION 'Room settings can only be changed in waiting lobby';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_room_mutations ON public.rooms;
CREATE TRIGGER trg_guard_room_mutations
  BEFORE INSERT OR UPDATE ON public.rooms
  FOR EACH ROW EXECUTE FUNCTION public.guard_room_mutations();

CREATE OR REPLACE FUNCTION public.guard_room_player_mutations()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_max_players INTEGER;
  v_count INTEGER;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT max_players INTO v_max_players FROM public.rooms WHERE code = NEW.room_code;
    IF v_max_players IS NOT NULL THEN
      SELECT count(*)::integer INTO v_count FROM public.room_players WHERE room_code = NEW.room_code;
      IF v_count >= v_max_players THEN
        RAISE EXCEPTION 'Room is full';
      END IF;
    END IF;

    IF NEW.is_bot = true AND NEW.uid NOT LIKE 'bot_%' THEN
      RAISE EXCEPTION 'Invalid bot identifier';
    END IF;

    IF current_setting('app.allow_player_rpc', true) IS DISTINCT FROM '1' THEN
      IF NEW.is_silenced = true OR NEW.disqualified_vote = true OR NEW.missed_turns <> 0 THEN
        RAISE EXCEPTION 'Invalid initial player state';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  IF current_setting('app.allow_player_rpc', true) IS DISTINCT FROM '1' THEN
    IF NEW.is_silenced IS DISTINCT FROM OLD.is_silenced
       OR NEW.disqualified_vote IS DISTINCT FROM OLD.disqualified_vote
       OR NEW.missed_turns IS DISTINCT FROM OLD.missed_turns
       OR NEW.post_game IS DISTINCT FROM OLD.post_game
       OR NEW.is_bot IS DISTINCT FROM OLD.is_bot
       OR NEW.uid IS DISTINCT FROM OLD.uid
       OR NEW.room_code IS DISTINCT FROM OLD.room_code THEN
      RAISE EXCEPTION 'Player gameplay flags can only be updated via server RPCs';
    END IF;

    IF NEW.is_spectator IS DISTINCT FROM OLD.is_spectator THEN
      IF NOT (
        NEW.is_spectator = false
        AND EXISTS (
          SELECT 1 FROM public.rooms r
          WHERE r.code = NEW.room_code AND r.status = 'waiting'
        )
      ) THEN
        RAISE EXCEPTION 'Spectator status can only be cleared in waiting lobby or via server RPCs';
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_room_player_mutations ON public.room_players;
CREATE TRIGGER trg_guard_room_player_mutations
  BEFORE INSERT OR UPDATE ON public.room_players
  FOR EACH ROW EXECUTE FUNCTION public.guard_room_player_mutations();

-- ----------------------------------------------------------------------------
-- 3. RATE-LIMITING TRIGGERS (CHAT & FRIEND REQUESTS)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_chat_rate_limit()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_recent INTEGER := 0;
BEGIN
  IF char_length(trim(COALESCE(NEW.text, ''))) < 1 THEN
    RAISE EXCEPTION 'Message cannot be empty';
  END IF;
  NEW.text := left(trim(NEW.text), 300);

  IF TG_TABLE_NAME = 'lobby_chat' THEN
    SELECT count(*)::integer INTO v_recent
    FROM public.lobby_chat
    WHERE room_code = NEW.room_code
      AND sender_uid = NEW.sender_uid
      AND created_at > now() - interval '3 seconds';
  ELSIF TG_TABLE_NAME = 'vote_chat' THEN
    SELECT count(*)::integer INTO v_recent
    FROM public.vote_chat
    WHERE room_code = NEW.room_code
      AND sender_uid = NEW.sender_uid
      AND created_at > now() - interval '3 seconds';
  ELSIF TG_TABLE_NAME = 'room_spy_messages' THEN
    SELECT count(*)::integer INTO v_recent
    FROM public.room_spy_messages
    WHERE room_code = NEW.room_code
      AND sender_uid = NEW.sender_uid
      AND created_at > now() - interval '3 seconds';
  END IF;

  IF v_recent >= 5 THEN
    RAISE EXCEPTION 'Rate limit exceeded: slow down';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_rate_limit_lobby_chat ON public.lobby_chat;
CREATE TRIGGER trg_rate_limit_lobby_chat
  BEFORE INSERT ON public.lobby_chat
  FOR EACH ROW EXECUTE FUNCTION public.guard_chat_rate_limit();

DROP TRIGGER IF EXISTS trg_rate_limit_vote_chat ON public.vote_chat;
CREATE TRIGGER trg_rate_limit_vote_chat
  BEFORE INSERT ON public.vote_chat
  FOR EACH ROW EXECUTE FUNCTION public.guard_chat_rate_limit();

DROP TRIGGER IF EXISTS trg_rate_limit_spy_chat ON public.room_spy_messages;
CREATE TRIGGER trg_rate_limit_spy_chat
  BEFORE INSERT ON public.room_spy_messages
  FOR EACH ROW EXECUTE FUNCTION public.guard_chat_rate_limit();

CREATE OR REPLACE FUNCTION public.guard_friend_request_limit()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_pending INTEGER;
BEGIN
  SELECT count(*)::integer INTO v_pending
  FROM public.friend_requests
  WHERE sender_uid = NEW.sender_uid;

  IF v_pending >= 25 THEN
    RAISE EXCEPTION 'Too many pending friend requests';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_limit_friend_requests ON public.friend_requests;
CREATE TRIGGER trg_limit_friend_requests
  BEFORE INSERT ON public.friend_requests
  FOR EACH ROW EXECUTE FUNCTION public.guard_friend_request_limit();

-- ----------------------------------------------------------------------------
-- 4. HARDENED RLS POLICIES
-- ----------------------------------------------------------------------------

-- Restrict room deletion to waiting/gameover via direct REST
DROP POLICY IF EXISTS rooms_delete_host ON public.rooms;
CREATE POLICY rooms_delete_host ON public.rooms
  FOR DELETE TO authenticated
  USING (host_uid = auth.uid() AND status IN ('waiting', 'gameover'));

-- room_players: non-hosts must join through join_room_safe / accept_join_request RPCs
DROP POLICY IF EXISTS room_players_insert ON public.room_players;
CREATE POLICY room_players_insert ON public.room_players
  FOR INSERT TO authenticated
  WITH CHECK (
    (uid = auth.uid()::text AND is_bot = false AND public.is_room_host(room_code, auth.uid()))
    OR (is_bot = true AND uid LIKE 'bot_%' AND public.is_room_host(room_code, auth.uid()))
  );

-- room_players update: players only update their own safe fields (name/avatar guarded by trigger)
DROP POLICY IF EXISTS room_players_update ON public.room_players;
CREATE POLICY room_players_update ON public.room_players
  FOR UPDATE TO authenticated
  USING (uid = auth.uid()::text)
  WITH CHECK (uid = auth.uid()::text);

-- join_requests: must target an existing waiting room
DROP POLICY IF EXISTS join_requests_insert ON public.join_requests;
CREATE POLICY join_requests_insert ON public.join_requests
  FOR INSERT TO authenticated
  WITH CHECK (
    uid = auth.uid()
    AND status = 'pending'
    AND EXISTS (
      SELECT 1 FROM public.rooms r
      WHERE r.code = room_code AND r.status = 'waiting'
    )
  );

-- room_invites: only room members may send invites
DROP POLICY IF EXISTS room_invites_insert ON public.room_invites;
CREATE POLICY room_invites_insert ON public.room_invites
  FOR INSERT TO authenticated
  WITH CHECK (
    sender_uid = auth.uid()
    AND public.is_room_member(room_code, auth.uid())
  );

-- room_clues: RPC-only! Block direct client inserts completely
DROP POLICY IF EXISTS room_clues_insert ON public.room_clues;

-- room_votes: strictly own vote, active non-spectator non-disqualified member, during voting phase
DROP POLICY IF EXISTS room_votes_insert ON public.room_votes;
CREATE POLICY room_votes_insert ON public.room_votes
  FOR INSERT TO authenticated
  WITH CHECK (
    voter_uid = auth.uid()::text
    AND EXISTS (
      SELECT 1 FROM public.rooms r
      JOIN public.room_players rp ON rp.room_code = r.code AND rp.uid = auth.uid()::text
      WHERE r.code = room_code
        AND r.status = 'voting'
        AND rp.is_spectator = false
        AND rp.disqualified_vote = false
    )
    AND (
      target_uid = 'SKIP'
      OR EXISTS (
        SELECT 1 FROM public.room_players tp
        WHERE tp.room_code = room_code
          AND tp.uid = target_uid
          AND tp.is_spectator = false
      )
    )
  );

DROP POLICY IF EXISTS room_votes_update ON public.room_votes;
CREATE POLICY room_votes_update ON public.room_votes
  FOR UPDATE TO authenticated
  USING (
    voter_uid = auth.uid()::text
    AND EXISTS (
      SELECT 1 FROM public.rooms r
      JOIN public.room_players rp ON rp.room_code = r.code AND rp.uid = auth.uid()::text
      WHERE r.code = room_code
        AND r.status = 'voting'
        AND rp.is_spectator = false
        AND rp.disqualified_vote = false
    )
  )
  WITH CHECK (
    voter_uid = auth.uid()::text
    AND (
      target_uid = 'SKIP'
      OR EXISTS (
        SELECT 1 FROM public.room_players tp
        WHERE tp.room_code = room_code
          AND tp.uid = target_uid
          AND tp.is_spectator = false
      )
    )
  );

-- room_voice_states: caller must be a member of the room
DROP POLICY IF EXISTS voice_states_upsert_self ON public.room_voice_states;
CREATE POLICY voice_states_upsert_self ON public.room_voice_states
  FOR ALL TO authenticated
  USING (uid = auth.uid() AND public.is_room_member(room_code, auth.uid()))
  WITH CHECK (uid = auth.uid() AND public.is_room_member(room_code, auth.uid()));

-- ----------------------------------------------------------------------------
-- 5. HARDENED SERVER RPCs (WITH TRIGGER FLAGS & ANTI-CHEAT TIMING CHECKS)
-- ----------------------------------------------------------------------------

-- Safe host transfer RPC
CREATE OR REPLACE FUNCTION public.transfer_room_host(
  p_room_code TEXT,
  p_new_host_uid UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
  v_target public.room_players%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND OR v_room.host_uid <> v_uid THEN
    RAISE EXCEPTION 'Only host can transfer leadership';
  END IF;

  SELECT * INTO v_target
  FROM public.room_players
  WHERE room_code = p_room_code
    AND uid = p_new_host_uid::text
    AND is_bot = false;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  PERFORM set_config('app.allow_room_rpc', '1', true);
  UPDATE public.rooms
  SET host_uid = p_new_host_uid,
      host_name = COALESCE(v_target.name, 'Commander')
  WHERE code = p_room_code;

  RETURN true;
END;
$$;

-- Hardened invite_friend_to_room
CREATE OR REPLACE FUNCTION public.invite_friend_to_room(
  p_room_code TEXT,
  p_friend_uid UUID,
  p_from_name TEXT,
  p_from_avatar TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  IF NOT public.is_room_member(p_room_code, v_uid) THEN
    RAISE EXCEPTION 'Not in room';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.friendships WHERE user_uid = v_uid AND friend_uid = p_friend_uid) THEN
    RAISE EXCEPTION 'Target is not a friend';
  END IF;
  IF NOT public.is_safe_image_url(p_from_avatar) THEN
    RAISE EXCEPTION 'Invalid avatar URL';
  END IF;

  PERFORM set_config('app.allow_room_rpc', '1', true);
  UPDATE public.rooms
  SET invited_players = array_append(invited_players, p_friend_uid::text)
  WHERE code = p_room_code
    AND NOT (p_friend_uid::text = ANY(invited_players));

  INSERT INTO public.room_invites (room_code, recipient_uid, sender_uid, from_name, from_avatar)
  VALUES (p_room_code, p_friend_uid, v_uid, left(COALESCE(NULLIF(trim(p_from_name), ''), 'Agent'), 48), COALESCE(p_from_avatar, ''))
  ON CONFLICT (recipient_uid, sender_uid) DO UPDATE
  SET room_code = EXCLUDED.room_code,
      from_name = EXCLUDED.from_name,
      from_avatar = EXCLUDED.from_avatar,
      created_at = now();
END;
$$;

-- Hardened accept_join_request (checks pending status & max_players capacity)
CREATE OR REPLACE FUNCTION public.accept_join_request(
  p_room_code TEXT,
  p_applicant_uid UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
  v_req public.join_requests%ROWTYPE;
  v_count INTEGER;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND OR v_room.host_uid <> v_uid THEN
    RAISE EXCEPTION 'Only host can accept join requests';
  END IF;

  SELECT * INTO v_req
  FROM public.join_requests
  WHERE room_code = p_room_code AND uid = p_applicant_uid AND status = 'pending';
  IF NOT FOUND THEN RETURN; END IF;

  SELECT count(*)::integer INTO v_count FROM public.room_players WHERE room_code = p_room_code;
  IF v_count >= v_room.max_players THEN
    RAISE EXCEPTION 'Room is full';
  END IF;

  UPDATE public.join_requests SET status = 'accepted'
  WHERE room_code = p_room_code AND uid = p_applicant_uid;

  PERFORM set_config('app.allow_player_rpc', '1', true);
  INSERT INTO public.room_players (room_code, uid, name, avatar, is_bot, is_spectator)
  VALUES (
    p_room_code,
    p_applicant_uid::text,
    left(COALESCE(NULLIF(trim(v_req.name), ''), 'Agent'), 48),
    CASE WHEN public.is_safe_image_url(v_req.avatar) THEN COALESCE(v_req.avatar, '') ELSE '' END,
    false,
    v_room.status IN ('playing', 'voting', 'spy_guess')
  )
  ON CONFLICT (room_code, uid) DO NOTHING;
END;
$$;

-- Hardened join_room_safe (prevents bypassing host approval on public waiting rooms)
CREATE OR REPLACE FUNCTION public.join_room_safe(
  p_room_code TEXT,
  p_name TEXT,
  p_avatar TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
  v_count INTEGER;
  v_is_spectator BOOLEAN;
  v_allowed BOOLEAN := false;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;

  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'not_found');
  END IF;

  IF EXISTS (SELECT 1 FROM public.room_players WHERE room_code = p_room_code AND uid = v_uid::text) THEN
    RETURN jsonb_build_object('ok', true);
  END IF;

  -- Check authorization rules matching client UX
  v_allowed :=
    v_room.host_uid = v_uid
    OR v_room.is_quick_match = true
    OR v_room.visibility = 'private'
    OR (v_uid::text = ANY(v_room.invited_players))
    OR v_room.status IN ('playing', 'voting', 'spy_guess')
    OR EXISTS (
      SELECT 1 FROM public.join_requests
      WHERE room_code = p_room_code AND uid = v_uid AND status = 'accepted'
    );

  IF NOT v_allowed THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'approval_required');
  END IF;

  SELECT count(*)::integer INTO v_count FROM public.room_players WHERE room_code = p_room_code;
  IF v_count >= v_room.max_players THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'full', 'count', v_count, 'max', v_room.max_players);
  END IF;

  v_is_spectator := v_room.status IN ('playing', 'voting', 'spy_guess');
  PERFORM set_config('app.allow_player_rpc', '1', true);
  INSERT INTO public.room_players (room_code, uid, name, avatar, is_bot, is_spectator)
  VALUES (
    p_room_code,
    v_uid::text,
    left(COALESCE(NULLIF(trim(p_name), ''), 'Agent'), 48),
    CASE WHEN public.is_safe_image_url(p_avatar) THEN COALESCE(p_avatar, '') ELSE '' END,
    false,
    v_is_spectator
  )
  ON CONFLICT DO NOTHING;

  DELETE FROM public.join_requests WHERE room_code = p_room_code AND uid = v_uid;
  RETURN jsonb_build_object('ok', true);
END;
$$;

-- Hardened leave_room_clean (sets app.allow_room_rpc)
CREATE OR REPLACE FUNCTION public.leave_room_clean(p_room_code TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
  v_next_host UUID;
  v_rem_count INTEGER;
BEGIN
  IF v_uid IS NULL THEN RETURN; END IF;

  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;

  DELETE FROM public.room_players WHERE room_code = p_room_code AND uid = v_uid::text;
  DELETE FROM public.room_voice_states WHERE room_code = p_room_code AND uid = v_uid;

  SELECT uid::uuid INTO v_next_host
  FROM public.room_players
  WHERE room_code = p_room_code AND is_bot = false
  ORDER BY is_spectator ASC, joined_at ASC
  LIMIT 1;

  IF NOT FOUND THEN
    DELETE FROM public.rooms WHERE code = p_room_code;
    RETURN;
  END IF;

  PERFORM set_config('app.allow_room_rpc', '1', true);
  IF v_room.host_uid = v_uid THEN
    UPDATE public.rooms SET host_uid = v_next_host WHERE code = p_room_code;
  END IF;

  SELECT count(*)::integer INTO v_rem_count
  FROM public.room_players
  WHERE room_code = p_room_code AND is_spectator = false;

  IF v_room.status IN ('playing', 'voting', 'resolving') AND v_rem_count < 3 THEN
    PERFORM public.reset_room_to_lobby_internal(p_room_code, 'Game paused: fewer than 3 active players', 'danger');
  END IF;
END;
$$;

-- Hardened claim_host_if_needed (sets app.allow_room_rpc)
CREATE OR REPLACE FUNCTION public.claim_host_if_needed(p_room_code TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
  v_host_active BOOLEAN;
  v_first_human UUID;
BEGIN
  IF v_uid IS NULL THEN RETURN; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.room_players
    WHERE room_code = p_room_code AND uid = v_room.host_uid::text AND is_bot = false AND is_spectator = false
  ) INTO v_host_active;

  IF NOT v_host_active THEN
    SELECT uid::uuid INTO v_first_human
    FROM public.room_players
    WHERE room_code = p_room_code AND is_bot = false
    ORDER BY is_spectator ASC, joined_at ASC
    LIMIT 1;

    IF v_first_human = v_uid THEN
      PERFORM set_config('app.allow_room_rpc', '1', true);
      UPDATE public.rooms SET host_uid = v_uid WHERE code = p_room_code;
    END IF;
  END IF;
END;
$$;

-- Hardened reset_room_to_lobby_internal (sets flags)
CREATE OR REPLACE FUNCTION public.reset_room_to_lobby_internal(
  p_room_code TEXT,
  p_ann_msg TEXT DEFAULT NULL,
  p_ann_type TEXT DEFAULT 'normal'
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM set_config('app.allow_room_rpc', '1', true);
  PERFORM set_config('app.allow_player_rpc', '1', true);

  DELETE FROM public.room_secrets WHERE room_code = p_room_code;
  DELETE FROM public.room_clues WHERE room_code = p_room_code;
  DELETE FROM public.room_votes WHERE room_code = p_room_code;
  DELETE FROM public.vote_chat WHERE room_code = p_room_code;
  DELETE FROM public.room_spy_messages WHERE room_code = p_room_code;

  UPDATE public.room_players
  SET is_spectator = false,
      post_game = NULL,
      is_silenced = false,
      disqualified_vote = false,
      missed_turns = 0
  WHERE room_code = p_room_code;

  UPDATE public.rooms
  SET status = 'waiting',
      round_num = 1,
      turn_order = ARRAY[]::TEXT[],
      turn_index = 0,
      turn_time_left = NULL,
      turn_ends_at = NULL,
      turn_grace_until = NULL,
      completed_turns_this_round = '{}'::jsonb,
      vote_ends_at = NULL,
      spy_guess_candidate_uid = NULL,
      spy_guess_options = NULL,
      spy_guess_ends_at = NULL,
      spy_guess_result = NULL,
      winner_team = NULL,
      active_word_category = NULL,
      active_custom_category_id = NULL,
      custom_category_words = NULL,
      active_custom_category_name = NULL,
      active_custom_category_image = NULL,
      revealed_word = NULL,
      revealed_word_ar = NULL,
      revealed_chameleon_word = NULL,
      revealed_chameleon_word_ar = NULL,
      revealed_spies = NULL,
      final_players = NULL,
      ejection_event = NULL,
      ejection_ends_at = NULL,
      blackout_active = false,
      blackout_ends_at = NULL,
      last_blackout_round = 0,
      announcement = CASE
        WHEN p_ann_msg IS NOT NULL THEN jsonb_build_object(
          'msg', p_ann_msg,
          'type', p_ann_type,
          'timestamp', (extract(epoch FROM clock_timestamp()) * 1000)::BIGINT
        )
        ELSE NULL
      END
  WHERE code = p_room_code;
END;
$$;

-- Hardened reset_room_to_lobby (HOST ONLY!)
CREATE OR REPLACE FUNCTION public.reset_room_to_lobby(p_room_code TEXT, p_reason TEXT DEFAULT NULL)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  IF v_room.host_uid <> v_uid THEN
    RAISE EXCEPTION 'Only host can reset room';
  END IF;
  PERFORM public.reset_room_to_lobby_internal(p_room_code, p_reason, CASE WHEN p_reason IS NOT NULL THEN 'danger' ELSE 'normal' END);
END;
$$;

-- Hardened start_room_match (requires status = 'waiting', sets flags)
CREATE OR REPLACE FUNCTION public.start_room_match(
  p_room_code TEXT,
  p_word_category TEXT,
  p_word_candidates JSONB,
  p_custom_cat_id UUID DEFAULT NULL,
  p_custom_cat_name TEXT DEFAULT NULL,
  p_custom_cat_image TEXT DEFAULT NULL,
  p_custom_words JSONB DEFAULT NULL,
  p_bot_spy_clues JSONB DEFAULT '[]'::jsonb,
  p_ann_msg TEXT DEFAULT 'Mission Started!'
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
  v_turn_order TEXT[];
  v_shuffled TEXT[];
  v_spies TEXT[];
  v_non_spies TEXT[];
  v_undercover TEXT;
  v_eff_spies INTEGER;
  v_eff_turn_sec INTEGER;
  v_picked JSONB;
  v_chameleon JSONB;
  v_cand_len INTEGER;
  v_pick_idx INTEGER;
  v_cham_idx INTEGER;
  v_secret_en TEXT;
  v_secret_ar TEXT;
  v_cham_en TEXT;
  v_cham_ar TEXT;
  v_crew_clues JSONB;
  v_now TIMESTAMPTZ := clock_timestamp();
  v_grace TIMESTAMPTZ;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;

  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
  IF v_room.host_uid <> v_uid THEN RAISE EXCEPTION 'Only host can start match'; END IF;
  IF v_room.status <> 'waiting' THEN RAISE EXCEPTION 'Match already in progress'; END IF;

  SELECT array_agg(uid ORDER BY joined_at ASC, uid ASC)
  INTO v_turn_order
  FROM public.room_players
  WHERE room_code = p_room_code;

  IF v_turn_order IS NULL OR array_length(v_turn_order, 1) < 3 THEN
    RAISE EXCEPTION 'Need at least 3 players';
  END IF;

  SELECT array_agg(uid ORDER BY random())
  INTO v_shuffled
  FROM public.room_players
  WHERE room_code = p_room_code;

  v_eff_spies := LEAST(GREATEST(v_room.spy_count, 1), array_length(v_shuffled, 1) - 1);
  v_spies := v_shuffled[1:v_eff_spies];
  v_non_spies := v_shuffled[(v_eff_spies + 1):array_length(v_shuffled, 1)];

  IF v_room.game_mode = 'undercover' AND array_length(v_non_spies, 1) > 0 THEN
    v_undercover := v_non_spies[1 + floor(random() * array_length(v_non_spies, 1))::integer];
  ELSE
    v_undercover := NULL;
  END IF;

  v_cand_len := COALESCE(jsonb_array_length(p_word_candidates), 0);
  IF v_cand_len < 1 THEN
    v_secret_en := 'Space Station';
    v_secret_ar := 'محطة الفضاء';
    v_cham_en := 'Moon Base';
    v_cham_ar := 'قاعدة القمر';
    v_crew_clues := '[]'::jsonb;
  ELSE
    v_pick_idx := floor(random() * v_cand_len)::integer;
    v_picked := p_word_candidates->v_pick_idx;
    v_secret_en := COALESCE(NULLIF(trim(v_picked->>'en'), ''), 'Space Station');
    v_secret_ar := COALESCE(NULLIF(trim(v_picked->>'ar'), ''), v_secret_en);
    v_crew_clues := COALESCE(v_picked->'botCrewClues', '[]'::jsonb);

    IF v_cand_len > 1 THEN
      v_cham_idx := (v_pick_idx + 1 + floor(random() * (v_cand_len - 1))::integer) % v_cand_len;
      v_chameleon := p_word_candidates->v_cham_idx;
      v_cham_en := COALESCE(NULLIF(trim(v_chameleon->>'en'), ''), v_secret_en);
      v_cham_ar := COALESCE(NULLIF(trim(v_chameleon->>'ar'), ''), v_cham_en);
    ELSE
      v_cham_en := v_secret_en;
      v_cham_ar := v_secret_ar;
    END IF;
  END IF;

  DELETE FROM public.room_clues WHERE room_code = p_room_code;
  DELETE FROM public.room_votes WHERE room_code = p_room_code;
  DELETE FROM public.vote_chat WHERE room_code = p_room_code;
  DELETE FROM public.room_spy_messages WHERE room_code = p_room_code;

  INSERT INTO public.room_secrets (
    room_code, secret_word, secret_word_ar, chameleon_word, chameleon_word_ar,
    spies, undercover_uid, bot_crew_clues, bot_spy_clues, category_word_pool
  )
  VALUES (
    p_room_code, v_secret_en, v_secret_ar, v_cham_en, v_cham_ar,
    v_spies, v_undercover, COALESCE(v_crew_clues, '[]'::jsonb), COALESCE(p_bot_spy_clues, '[]'::jsonb),
    COALESCE(
      (
        SELECT jsonb_agg(jsonb_build_object('en', item->>'en', 'ar', COALESCE(NULLIF(item->>'ar', ''), item->>'en')))
        FROM jsonb_array_elements(COALESCE(p_custom_words, p_word_candidates, '[]'::jsonb)) AS item
      ),
      '[]'::jsonb
    )
  )
  ON CONFLICT (room_code) DO UPDATE
  SET secret_word = EXCLUDED.secret_word,
      secret_word_ar = EXCLUDED.secret_word_ar,
      chameleon_word = EXCLUDED.chameleon_word,
      chameleon_word_ar = EXCLUDED.chameleon_word_ar,
      spies = EXCLUDED.spies,
      undercover_uid = EXCLUDED.undercover_uid,
      bot_crew_clues = EXCLUDED.bot_crew_clues,
      bot_spy_clues = EXCLUDED.bot_spy_clues,
      category_word_pool = EXCLUDED.category_word_pool;

  IF p_custom_cat_id IS NOT NULL THEN
    PERFORM set_config('app.allow_playcount_rpc', '1', true);
    UPDATE public.custom_categories
    SET play_count = play_count + 1
    WHERE id = p_custom_cat_id
      AND (is_published = true OR creator_uid = v_uid);
  END IF;

  PERFORM set_config('app.allow_room_rpc', '1', true);
  PERFORM set_config('app.allow_player_rpc', '1', true);

  UPDATE public.room_players
  SET is_spectator = false,
      post_game = NULL,
      is_silenced = false,
      disqualified_vote = false,
      missed_turns = 0
  WHERE room_code = p_room_code;

  v_eff_turn_sec := CASE WHEN v_room.game_mode = 'rapid' THEN 7 ELSE GREATEST(7, v_room.turn_seconds) END;
  v_grace := v_now + interval '2 seconds';

  UPDATE public.rooms
  SET status = 'playing',
      round_num = 1,
      turn_order = v_turn_order,
      turn_index = 0,
      turn_time_left = v_eff_turn_sec,
      turn_grace_until = v_grace,
      turn_ends_at = v_grace + make_interval(secs => v_eff_turn_sec),
      completed_turns_this_round = '{}'::jsonb,
      vote_ends_at = NULL,
      spy_guess_candidate_uid = NULL,
      spy_guess_options = NULL,
      spy_guess_ends_at = NULL,
      spy_guess_result = NULL,
      winner_team = NULL,
      active_word_category = COALESCE(p_word_category, 'players'),
      active_custom_category_id = p_custom_cat_id,
      custom_category_words = p_custom_words,
      active_custom_category_name = p_custom_cat_name,
      active_custom_category_image = CASE WHEN public.is_safe_image_url(p_custom_cat_image) THEN p_custom_cat_image ELSE NULL END,
      revealed_word = NULL,
      revealed_word_ar = NULL,
      revealed_chameleon_word = NULL,
      revealed_chameleon_word_ar = NULL,
      revealed_spies = NULL,
      final_players = NULL,
      ejection_event = NULL,
      ejection_ends_at = NULL,
      blackout_active = false,
      blackout_ends_at = NULL,
      last_blackout_round = 0,
      announcement = jsonb_build_object(
        'msg', COALESCE(p_ann_msg, 'Mission Started!'),
        'type', 'normal',
        'timestamp', (extract(epoch FROM v_now) * 1000)::BIGINT
      )
  WHERE code = p_room_code;
END;
$$;

-- Hardened advance_room_turn_internal (sets flags)
CREATE OR REPLACE FUNCTION public.advance_room_turn_internal(
  p_room_code TEXT,
  p_expected_turn_index INTEGER DEFAULT NULL,
  p_expected_round INTEGER DEFAULT NULL,
  p_was_timeout BOOLEAN DEFAULT false,
  p_timeout_msg TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_room public.rooms%ROWTYPE;
  v_active_uids TEXT[];
  v_completed JSONB;
  v_curr_speaker TEXT;
  v_speaker_name TEXT;
  v_is_bot BOOLEAN;
  v_missed INTEGER;
  v_afk_kicked TEXT := NULL;
  v_unplayed TEXT[];
  v_next_round INTEGER;
  v_round_changed BOOLEAN := false;
  v_next_turn_order TEXT[];
  v_next_idx INTEGER := 0;
  v_cand TEXT;
  v_i INTEGER;
  v_found_idx INTEGER := -1;
  v_eff_turn_sec INTEGER;
  v_now TIMESTAMPTZ := clock_timestamp();
  v_grace TIMESTAMPTZ := NULL;
  v_turn_ends TIMESTAMPTZ;
BEGIN
  PERFORM set_config('app.allow_room_rpc', '1', true);
  PERFORM set_config('app.allow_player_rpc', '1', true);

  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND OR v_room.status <> 'playing' OR array_length(v_room.turn_order, 1) IS NULL THEN
    RETURN jsonb_build_object('changed', false);
  END IF;

  IF p_expected_round IS NOT NULL AND v_room.round_num <> p_expected_round THEN
    RETURN jsonb_build_object('changed', false);
  END IF;
  IF p_expected_turn_index IS NOT NULL AND v_room.turn_index <> p_expected_turn_index THEN
    RETURN jsonb_build_object('changed', false);
  END IF;

  v_completed := COALESCE(v_room.completed_turns_this_round, '{}'::jsonb);
  v_curr_speaker := v_room.turn_order[v_room.turn_index + 1];

  IF v_curr_speaker IS NOT NULL THEN
    SELECT name, is_bot, missed_turns
    INTO v_speaker_name, v_is_bot, v_missed
    FROM public.room_players
    WHERE room_code = p_room_code AND uid = v_curr_speaker;

    IF FOUND THEN
      IF p_was_timeout THEN
        v_missed := COALESCE(v_missed, 0) + 1;
        IF v_missed >= 3 THEN
          UPDATE public.room_players SET missed_turns = v_missed, is_spectator = true
          WHERE room_code = p_room_code AND uid = v_curr_speaker;
          v_afk_kicked := v_speaker_name;
        ELSE
          UPDATE public.room_players SET missed_turns = v_missed
          WHERE room_code = p_room_code AND uid = v_curr_speaker;
        END IF;
      ELSE
        UPDATE public.room_players SET missed_turns = 0
        WHERE room_code = p_room_code AND uid = v_curr_speaker;
      END IF;
      v_completed := v_completed || jsonb_build_object(v_curr_speaker, true);
    END IF;
  END IF;

  PERFORM 1 FROM public.room_secrets rs WHERE rs.room_code = p_room_code;
  IF FOUND THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.room_players rp, public.room_secrets rs
      WHERE rp.room_code = p_room_code AND rs.room_code = p_room_code
        AND rp.is_spectator = false AND rp.uid = ANY(rs.spies)
    ) THEN
      PERFORM public.finish_match_with_winner_internal(p_room_code, 'crew', NULL, 'All spies vanished — Crew wins!');
      RETURN jsonb_build_object('changed', true, 'ended', 'crew');
    END IF;
  END IF;

  SELECT array_agg(uid ORDER BY joined_at ASC, uid ASC)
  INTO v_active_uids
  FROM public.room_players
  WHERE room_code = p_room_code AND is_spectator = false;

  IF v_active_uids IS NULL OR array_length(v_active_uids, 1) < 3 THEN
    PERFORM public.reset_room_to_lobby_internal(p_room_code, 'Not enough active players', 'danger');
    RETURN jsonb_build_object('changed', true, 'reset', true);
  END IF;

  SELECT array_agg(u) INTO v_unplayed
  FROM unnest(v_active_uids) AS u
  WHERE NOT (v_completed ? u);

  v_eff_turn_sec := CASE WHEN v_room.game_mode = 'rapid' THEN 7 ELSE GREATEST(7, v_room.turn_seconds) END;

  IF v_unplayed IS NULL OR array_length(v_unplayed, 1) = 0 THEN
    v_next_round := v_room.round_num + 1;
    v_round_changed := true;
    v_completed := '{}'::jsonb;
    v_next_turn_order := v_active_uids;
    v_next_idx := 0;
    DELETE FROM public.room_votes WHERE room_code = p_room_code;
  ELSE
    v_next_round := v_room.round_num;
    v_next_turn_order := v_room.turn_order;

    FOR v_i IN (v_room.turn_index + 2)..COALESCE(array_length(v_next_turn_order, 1), 0) LOOP
      v_cand := v_next_turn_order[v_i];
      IF v_cand = ANY(v_unplayed) THEN
        v_found_idx := v_i - 1;
        EXIT;
      END IF;
    END LOOP;

    IF v_found_idx = -1 THEN
      FOR v_i IN 1..LEAST(v_room.turn_index + 1, COALESCE(array_length(v_next_turn_order, 1), 0)) LOOP
        v_cand := v_next_turn_order[v_i];
        IF v_cand = ANY(v_unplayed) THEN
          v_found_idx := v_i - 1;
          EXIT;
        END IF;
      END LOOP;
    END IF;

    IF v_found_idx = -1 THEN
      v_next_turn_order := v_active_uids;
      v_found_idx := GREATEST(0, COALESCE(array_position(v_next_turn_order, v_unplayed[1]), 1) - 1);
    END IF;

    v_next_idx := v_found_idx;
  END IF;

  IF v_round_changed THEN
    v_grace := v_now + interval '2 seconds';
  END IF;
  v_turn_ends := COALESCE(v_grace, v_now) + make_interval(secs => v_eff_turn_sec);

  UPDATE public.rooms
  SET round_num = v_next_round,
      completed_turns_this_round = v_completed,
      turn_order = v_next_turn_order,
      turn_index = v_next_idx,
      turn_time_left = v_eff_turn_sec,
      turn_grace_until = v_grace,
      turn_ends_at = v_turn_ends,
      blackout_active = false,
      announcement = CASE
        WHEN v_afk_kicked IS NOT NULL THEN jsonb_build_object(
          'msg', v_afk_kicked || ' auto-removed (AFK)',
          'type', 'danger',
          'timestamp', (extract(epoch FROM v_now) * 1000)::BIGINT
        )
        WHEN p_was_timeout AND NOT COALESCE(v_is_bot, false) AND p_timeout_msg IS NOT NULL THEN jsonb_build_object(
          'msg', p_timeout_msg,
          'type', 'normal',
          'timestamp', (extract(epoch FROM v_now) * 1000)::BIGINT
        )
        ELSE announcement
      END
  WHERE code = p_room_code;

  RETURN jsonb_build_object('changed', true, 'roundChanged', v_round_changed);
END;
$$;

-- Hardened advance_room_turn (blocks premature timeout kicks!)
CREATE OR REPLACE FUNCTION public.advance_room_turn(
  p_room_code TEXT,
  p_expected_turn_index INTEGER DEFAULT NULL,
  p_was_timeout BOOLEAN DEFAULT false,
  p_expected_round INTEGER DEFAULT NULL,
  p_timeout_msg TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
  v_curr_speaker TEXT;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code;
  IF NOT FOUND THEN RETURN jsonb_build_object('changed', false); END IF;
  v_curr_speaker := v_room.turn_order[v_room.turn_index + 1];

  IF v_room.host_uid <> v_uid AND v_curr_speaker <> v_uid::text THEN
    RAISE EXCEPTION 'Only host or current speaker can advance turn';
  END IF;

  IF p_was_timeout AND v_room.turn_ends_at IS NOT NULL AND clock_timestamp() < v_room.turn_ends_at - interval '2 seconds' THEN
    RETURN jsonb_build_object('changed', false, 'reason', 'turn_not_expired');
  END IF;

  RETURN public.advance_room_turn_internal(p_room_code, p_expected_turn_index, p_expected_round, p_was_timeout, p_timeout_msg);
END;
$$;

-- Hardened submit_room_clue (sets player flag)
CREATE OR REPLACE FUNCTION public.submit_room_clue(
  p_room_code TEXT,
  p_word TEXT,
  p_target_round INTEGER,
  p_target_turn_index INTEGER
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid TEXT := auth.uid()::text;
  v_room public.rooms%ROWTYPE;
  v_secret public.room_secrets%ROWTYPE;
  v_player public.room_players%ROWTYPE;
  v_clean TEXT := trim(COALESCE(p_word, ''));
  v_is_spy BOOLEAN;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  IF char_length(v_clean) < 1 OR char_length(v_clean) > 64 THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_length');
  END IF;
  IF v_clean ~ '\s' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'one_word_only');
  END IF;

  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND OR v_room.status <> 'playing' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'not_playing');
  END IF;
  IF v_room.round_num <> p_target_round OR v_room.turn_index <> p_target_turn_index THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'stale_turn');
  END IF;
  IF v_room.turn_order[p_target_turn_index + 1] <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'not_your_turn');
  END IF;
  IF COALESCE(v_room.completed_turns_this_round, '{}'::jsonb) ? v_uid THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'already_played');
  END IF;

  SELECT * INTO v_player FROM public.room_players WHERE room_code = p_room_code AND uid = v_uid;
  IF NOT FOUND OR v_player.is_spectator THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'not_active');
  END IF;

  SELECT * INTO v_secret FROM public.room_secrets WHERE room_code = p_room_code;
  v_is_spy := v_uid = ANY(v_secret.spies);

  IF NOT v_is_spy THEN
    IF lower(v_clean) = lower(trim(v_secret.secret_word)) OR lower(v_clean) = lower(trim(v_secret.secret_word_ar)) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'secret_word_forbidden');
    END IF;
  ELSIF v_room.game_mode = 'chameleon' THEN
    IF lower(v_clean) = lower(trim(COALESCE(v_secret.chameleon_word, ''))) OR lower(v_clean) = lower(trim(COALESCE(v_secret.chameleon_word_ar, ''))) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'secret_word_forbidden');
    END IF;
  END IF;

  PERFORM set_config('app.allow_player_rpc', '1', true);
  PERFORM set_config('app.allow_room_rpc', '1', true);

  INSERT INTO public.room_clues (room_code, sender_uid, sender_name, sender_avatar, clue_text, round_num, is_bot)
  VALUES (p_room_code, v_uid, COALESCE(v_player.name, 'Agent'), COALESCE(v_player.avatar, ''), v_clean, p_target_round, false);

  UPDATE public.room_players SET is_silenced = false, missed_turns = 0
  WHERE room_code = p_room_code AND uid = v_uid;

  PERFORM public.advance_room_turn_internal(p_room_code, p_target_turn_index, p_target_round, false, NULL);
  RETURN jsonb_build_object('ok', true);
END;
$$;

-- Hardened trigger_emergency_vote (sets app.allow_room_rpc)
CREATE OR REPLACE FUNCTION public.trigger_emergency_vote(
  p_room_code TEXT,
  p_ann_msg TEXT DEFAULT 'Emergency Vote Initiated!'
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid TEXT := auth.uid()::text;
  v_room public.rooms%ROWTYPE;
  v_now TIMESTAMPTZ := clock_timestamp();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND OR v_room.status <> 'playing' THEN RETURN false; END IF;
  IF v_room.turn_order[v_room.turn_index + 1] <> v_uid THEN RETURN false; END IF;
  IF (v_room.ejection_ends_at IS NOT NULL AND v_now < v_room.ejection_ends_at)
     OR (v_room.turn_grace_until IS NOT NULL AND v_now < v_room.turn_grace_until) THEN
    RETURN false;
  END IF;

  DELETE FROM public.room_votes WHERE room_code = p_room_code;
  DELETE FROM public.vote_chat WHERE room_code = p_room_code;

  PERFORM set_config('app.allow_room_rpc', '1', true);
  UPDATE public.rooms
  SET status = 'voting',
      vote_ends_at = v_now + interval '45 seconds',
      turn_grace_until = NULL,
      turn_ends_at = NULL,
      announcement = jsonb_build_object(
        'msg', COALESCE(p_ann_msg, 'Emergency Vote!'),
        'type', 'danger',
        'timestamp', (extract(epoch FROM v_now) * 1000)::BIGINT
      )
  WHERE code = p_room_code;

  RETURN true;
END;
$$;

-- Hardened finish_match_with_winner_internal (sets flags)
CREATE OR REPLACE FUNCTION public.finish_match_with_winner_internal(
  p_room_code TEXT,
  p_winner_team TEXT,
  p_ejection_event JSONB DEFAULT NULL,
  p_ann_msg TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_room public.rooms%ROWTYPE;
  v_secret public.room_secrets%ROWTYPE;
  v_players_snapshot JSONB;
  v_now TIMESTAMPTZ := clock_timestamp();
BEGIN
  PERFORM set_config('app.allow_room_rpc', '1', true);
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code;
  SELECT * INTO v_secret FROM public.room_secrets WHERE room_code = p_room_code;

  SELECT jsonb_object_agg(
    rp.uid,
    jsonb_build_object(
      'uid', rp.uid,
      'name', rp.name,
      'avatar', rp.avatar,
      'isBot', rp.is_bot,
      'isSpectator', rp.is_spectator,
      'role', CASE
        WHEN rp.uid = ANY(v_secret.spies) THEN 'spy'
        WHEN rp.uid = v_secret.undercover_uid THEN 'undercover'
        ELSE 'crew'
      END,
      'chameleonWord', CASE WHEN rp.uid = ANY(v_secret.spies) AND v_room.game_mode = 'chameleon' THEN v_secret.chameleon_word ELSE NULL END,
      'chameleonWordAr', CASE WHEN rp.uid = ANY(v_secret.spies) AND v_room.game_mode = 'chameleon' THEN v_secret.chameleon_word_ar ELSE NULL END
    )
  ) INTO v_players_snapshot
  FROM public.room_players rp
  WHERE rp.room_code = p_room_code;

  IF v_room.status <> 'gameover' AND v_secret.spies IS NOT NULL THEN
    PERFORM set_config('app.allow_score_rpc', '1', true);
    UPDATE public.profiles p
    SET score = p.score + CASE
      WHEN (p_winner_team = 'spies' AND p.uid::text = ANY(v_secret.spies))
        OR (p_winner_team = 'crew' AND NOT (p.uid::text = ANY(v_secret.spies)))
      THEN 35
      ELSE 10
    END
    FROM public.room_players rp
    WHERE rp.room_code = p_room_code
      AND rp.is_bot = false
      AND rp.uid = p.uid::text;
  END IF;

  UPDATE public.rooms
  SET status = 'gameover',
      winner_team = p_winner_team,
      revealed_word = v_secret.secret_word,
      revealed_word_ar = v_secret.secret_word_ar,
      revealed_chameleon_word = CASE WHEN v_room.game_mode = 'chameleon' THEN v_secret.chameleon_word ELSE NULL END,
      revealed_chameleon_word_ar = CASE WHEN v_room.game_mode = 'chameleon' THEN v_secret.chameleon_word_ar ELSE NULL END,
      revealed_spies = v_secret.spies,
      final_players = COALESCE(v_players_snapshot, '{}'::jsonb),
      ejection_event = COALESCE(p_ejection_event, ejection_event),
      vote_ends_at = NULL,
      blackout_active = false,
      announcement = CASE
        WHEN p_ann_msg IS NOT NULL THEN jsonb_build_object(
          'msg', p_ann_msg,
          'type', CASE WHEN p_winner_team = 'crew' THEN 'success' ELSE 'danger' END,
          'timestamp', (extract(epoch FROM v_now) * 1000)::BIGINT
        )
        ELSE announcement
      END
  WHERE code = p_room_code;
END;
$$;

-- Hardened resolve_room_votes (blocks premature host resolution!)
CREATE OR REPLACE FUNCTION public.resolve_room_votes(p_room_code TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.rooms%ROWTYPE;
  v_secret public.room_secrets%ROWTYPE;
  v_ejected_uid TEXT := NULL;
  v_ejected_name TEXT;
  v_ejected_avatar TEXT;
  v_is_ejected_spy BOOLEAN;
  v_top_count INTEGER := 0;
  v_tie_count INTEGER := 0;
  v_unvoted_humans INTEGER := 0;
  v_ejection_ev JSONB;
  v_ejection_ends TIMESTAMPTZ;
  v_now TIMESTAMPTZ := clock_timestamp();
  v_next_round INTEGER;
  v_eff_turn_sec INTEGER;
  v_active_uids TEXT[];
  v_rem_spies INTEGER;
  v_rem_inno INTEGER;
  v_spies_win BOOLEAN;
  v_options JSONB;
  v_decoys JSONB;
  v_grace TIMESTAMPTZ;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND OR v_room.host_uid <> v_uid OR v_room.status <> 'voting' THEN
    RETURN jsonb_build_object('outcome', 'noop');
  END IF;

  -- Require all eligible human voters to have voted OR vote timer expired
  SELECT count(*)::integer INTO v_unvoted_humans
  FROM public.room_players rp
  WHERE rp.room_code = p_room_code
    AND rp.is_bot = false
    AND rp.is_spectator = false
    AND rp.disqualified_vote = false
    AND NOT EXISTS (
      SELECT 1 FROM public.room_votes rv
      WHERE rv.room_code = p_room_code AND rv.voter_uid = rp.uid
    );

  IF v_unvoted_humans > 0 AND v_room.vote_ends_at IS NOT NULL AND v_now < v_room.vote_ends_at - interval '2 seconds' THEN
    RETURN jsonb_build_object('outcome', 'waiting_votes');
  END IF;

  PERFORM set_config('app.allow_room_rpc', '1', true);
  PERFORM set_config('app.allow_player_rpc', '1', true);

  SELECT * INTO v_secret FROM public.room_secrets WHERE room_code = p_room_code;

  PERFORM public.run_bot_votes(p_room_code, true);

  WITH tally AS (
    SELECT rv.target_uid, count(*)::integer AS cnt
    FROM public.room_votes rv
    JOIN public.room_players rp ON rp.room_code = p_room_code AND rp.uid = rv.target_uid
    WHERE rv.room_code = p_room_code AND rv.target_uid <> 'SKIP'
    GROUP BY rv.target_uid
    ORDER BY cnt DESC
  )
  SELECT
    (SELECT target_uid FROM tally LIMIT 1),
    COALESCE((SELECT cnt FROM tally LIMIT 1), 0),
    (SELECT count(*)::integer FROM tally WHERE cnt = (SELECT cnt FROM tally LIMIT 1))
  INTO v_ejected_uid, v_top_count, v_tie_count;

  IF v_top_count = 0 OR v_tie_count > 1 THEN
    v_ejected_uid := NULL;
  END IF;

  UPDATE public.room_players
  SET disqualified_vote = false, is_silenced = false
  WHERE room_code = p_room_code;

  DELETE FROM public.room_votes WHERE room_code = p_room_code;
  DELETE FROM public.vote_chat WHERE room_code = p_room_code;

  v_next_round := v_room.round_num + 1;
  v_eff_turn_sec := CASE WHEN v_room.game_mode = 'rapid' THEN 7 ELSE GREATEST(7, v_room.turn_seconds) END;

  IF v_ejected_uid IS NULL THEN
    SELECT array_agg(uid ORDER BY joined_at ASC, uid ASC) INTO v_active_uids
    FROM public.room_players WHERE room_code = p_room_code AND is_spectator = false;

    v_grace := v_now + interval '2 seconds';
    UPDATE public.rooms
    SET status = 'playing',
        round_num = v_next_round,
        turn_order = COALESCE(v_active_uids, ARRAY[]::TEXT[]),
        turn_index = 0,
        completed_turns_this_round = '{}'::jsonb,
        turn_time_left = v_eff_turn_sec,
        turn_grace_until = v_grace,
        turn_ends_at = v_grace + make_interval(secs => v_eff_turn_sec),
        vote_ends_at = NULL,
        blackout_active = false
    WHERE code = p_room_code;

    RETURN jsonb_build_object('outcome', 'nobody_ejected');
  END IF;

  SELECT name, avatar INTO v_ejected_name, v_ejected_avatar
  FROM public.room_players WHERE room_code = p_room_code AND uid = v_ejected_uid;

  v_is_ejected_spy := v_ejected_uid = ANY(v_secret.spies);
  v_ejection_ev := jsonb_build_object(
    'uid', v_ejected_uid,
    'name', COALESCE(v_ejected_name, '?'),
    'avatar', COALESCE(v_ejected_avatar, ''),
    'isSpy', v_is_ejected_spy,
    'timestamp', (extract(epoch FROM v_now) * 1000)::BIGINT
  );

  UPDATE public.room_players SET is_spectator = true
  WHERE room_code = p_room_code AND uid = v_ejected_uid;

  v_ejection_ends := v_now + interval '5.3 seconds';

  SELECT count(*)::integer INTO v_rem_spies
  FROM public.room_players
  WHERE room_code = p_room_code AND is_spectator = false AND uid = ANY(v_secret.spies);

  IF v_is_ejected_spy AND v_rem_spies = 0 THEN
    IF v_room.allow_spy_last_chance THEN
      SELECT COALESCE(jsonb_agg(item), '[]'::jsonb) INTO v_decoys
      FROM (
        SELECT item
        FROM jsonb_array_elements(COALESCE(NULLIF(v_secret.category_word_pool, '[]'::jsonb), v_secret.bot_crew_clues, '[]'::jsonb)) AS item
        WHERE lower(trim(COALESCE(item->>'en', ''))) <> lower(trim(v_secret.secret_word))
          AND NULLIF(trim(COALESCE(item->>'en', '')), '') IS NOT NULL
        ORDER BY random()
        LIMIT 5
      ) sub;

      SELECT jsonb_agg(opt ORDER BY random()) INTO v_options
      FROM (
        SELECT jsonb_build_object('en', v_secret.secret_word, 'ar', v_secret.secret_word_ar) AS opt
        UNION ALL
        SELECT jsonb_build_object('en', d->>'en', 'ar', COALESCE(NULLIF(d->>'ar', ''), d->>'en'))
        FROM jsonb_array_elements(v_decoys) AS d
      ) combined;

      UPDATE public.rooms
      SET status = 'spy_guess',
          ejection_event = v_ejection_ev,
          ejection_ends_at = v_ejection_ends,
          spy_guess_candidate_uid = v_ejected_uid,
          spy_guess_options = COALESCE(v_options, jsonb_build_array(jsonb_build_object('en', v_secret.secret_word, 'ar', v_secret.secret_word_ar))),
          spy_guess_ends_at = v_ejection_ends + interval '15 seconds',
          spy_guess_result = NULL,
          vote_ends_at = NULL,
          blackout_active = false
      WHERE code = p_room_code;

      RETURN jsonb_build_object('outcome', 'spy_last_chance', 'ejectedName', v_ejected_name);
    END IF;

    PERFORM public.finish_match_with_winner_internal(p_room_code, 'crew', v_ejection_ev, NULL);
    RETURN jsonb_build_object('outcome', 'crew_win', 'ejectedName', v_ejected_name);
  END IF;

  SELECT array_agg(uid ORDER BY joined_at ASC, uid ASC) INTO v_active_uids
  FROM public.room_players WHERE room_code = p_room_code AND is_spectator = false;

  v_rem_inno := COALESCE(array_length(v_active_uids, 1), 0) - v_rem_spies;

  IF COALESCE(array_length(v_active_uids, 1), 0) < 3 THEN
    v_spies_win := v_rem_spies > 0;
  ELSIF v_room.game_mode = 'mole' THEN
    v_spies_win := v_rem_spies >= v_rem_inno;
  ELSE
    v_spies_win := v_rem_inno = 0 OR v_rem_spies > v_rem_inno;
  END IF;

  IF v_spies_win THEN
    PERFORM public.finish_match_with_winner_internal(p_room_code, 'spies', v_ejection_ev, NULL);
    RETURN jsonb_build_object('outcome', 'spies_win', 'ejectedName', v_ejected_name);
  END IF;

  UPDATE public.rooms
  SET status = 'playing',
      round_num = v_next_round,
      turn_order = COALESCE(v_active_uids, ARRAY[]::TEXT[]),
      turn_index = 0,
      completed_turns_this_round = '{}'::jsonb,
      turn_time_left = v_eff_turn_sec,
      ejection_event = v_ejection_ev,
      ejection_ends_at = v_ejection_ends,
      turn_grace_until = v_ejection_ends,
      turn_ends_at = v_ejection_ends + make_interval(secs => v_eff_turn_sec),
      vote_ends_at = NULL,
      blackout_active = false
  WHERE code = p_room_code;

  RETURN jsonb_build_object(
    'outcome', CASE WHEN v_is_ejected_spy THEN 'spy_ejected_continue' ELSE 'innocent_ejected_continue' END,
    'ejectedName', v_ejected_name
  );
END;
$$;

-- Hardened submit_spy_last_chance_guess (host cannot override human spy before timeout!)
CREATE OR REPLACE FUNCTION public.submit_spy_last_chance_guess(
  p_room_code TEXT,
  p_guessed_word TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid TEXT := auth.uid()::text;
  v_room public.rooms%ROWTYPE;
  v_secret public.room_secrets%ROWTYPE;
  v_correct BOOLEAN;
  v_winner TEXT;
  v_is_bot_spy BOOLEAN;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND OR v_room.status <> 'spy_guess' THEN
    RETURN jsonb_build_object('noop', true);
  END IF;

  v_is_bot_spy := COALESCE(v_room.spy_guess_candidate_uid, '') LIKE 'bot_%';

  IF v_room.spy_guess_candidate_uid <> v_uid THEN
    IF v_room.host_uid <> auth.uid() THEN
      RAISE EXCEPTION 'Only caught spy or host timeout can resolve spy guess';
    END IF;
    IF NOT v_is_bot_spy AND v_room.spy_guess_ends_at IS NOT NULL AND clock_timestamp() < v_room.spy_guess_ends_at - interval '2 seconds' THEN
      RAISE EXCEPTION 'Spy still has time to guess';
    END IF;
  END IF;

  PERFORM set_config('app.allow_room_rpc', '1', true);
  SELECT * INTO v_secret FROM public.room_secrets WHERE room_code = p_room_code;
  v_correct := lower(trim(COALESCE(p_guessed_word, ''))) = lower(trim(v_secret.secret_word))
               OR (NULLIF(trim(v_secret.secret_word_ar), '') IS NOT NULL AND lower(trim(COALESCE(p_guessed_word, ''))) = lower(trim(v_secret.secret_word_ar)));
  v_winner := CASE WHEN v_correct THEN 'spies' ELSE 'crew' END;

  UPDATE public.rooms
  SET spy_guess_result = jsonb_build_object(
        'spyUid', v_room.spy_guess_candidate_uid,
        'guessedWord', COALESCE(p_guessed_word, ''),
        'isCorrect', v_correct
      ),
      spy_guess_candidate_uid = NULL,
      spy_guess_options = NULL,
      spy_guess_ends_at = NULL
  WHERE code = p_room_code;

  PERFORM public.finish_match_with_winner_internal(p_room_code, v_winner, NULL, NULL);
  RETURN jsonb_build_object('isCorrect', v_correct, 'winnerTeam', v_winner);
END;
$$;

-- Hardened return_to_lobby_after_game (sets app.allow_player_rpc)
CREATE OR REPLACE FUNCTION public.return_to_lobby_after_game(p_room_code TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid TEXT := auth.uid()::text;
  v_room public.rooms%ROWTYPE;
  v_all_in_lobby BOOLEAN;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_room FROM public.rooms WHERE code = p_room_code FOR UPDATE;
  IF NOT FOUND OR v_room.status <> 'gameover' THEN RETURN false; END IF;

  PERFORM set_config('app.allow_player_rpc', '1', true);
  UPDATE public.room_players
  SET post_game = 'inLobby', is_spectator = false
  WHERE room_code = p_room_code AND uid = v_uid;

  SELECT NOT EXISTS (
    SELECT 1 FROM public.room_players
    WHERE room_code = p_room_code AND is_bot = false AND COALESCE(post_game, '') <> 'inLobby'
  ) INTO v_all_in_lobby;

  IF v_all_in_lobby THEN
    PERFORM public.reset_room_to_lobby_internal(p_room_code, NULL, 'normal');
    RETURN true;
  END IF;

  RETURN false;
END;
$$;

-- Hardened ensure_user_profile (validates avatar URL)
CREATE OR REPLACE FUNCTION public.ensure_user_profile(
  p_name TEXT DEFAULT NULL,
  p_avatar TEXT DEFAULT NULL,
  p_claim_username BOOLEAN DEFAULT false
)
RETURNS public.profiles
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_prof public.profiles%ROWTYPE;
  v_clean_name TEXT;
  v_clean_avatar TEXT;
  v_chars TEXT := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code TEXT;
  v_i INTEGER;
  v_tries INTEGER := 0;
  v_uname_lower TEXT;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_prof FROM public.profiles WHERE uid = v_uid;
  v_clean_name := NULLIF(left(trim(COALESCE(p_name, '')), 48), '');
  v_clean_avatar := NULLIF(trim(COALESCE(p_avatar, '')), '');
  IF v_clean_avatar IS NOT NULL AND NOT public.is_safe_image_url(v_clean_avatar) THEN
    v_clean_avatar := NULL;
  END IF;

  IF FOUND THEN
    IF v_clean_name IS NOT NULL OR v_clean_avatar IS NOT NULL THEN
      UPDATE public.profiles
      SET
        name = COALESCE(v_clean_name, name),
        avatar = COALESCE(v_clean_avatar, avatar),
        updated_at = now()
      WHERE uid = v_uid
      RETURNING * INTO v_prof;
    END IF;
    RETURN v_prof;
  END IF;

  v_clean_name := COALESCE(v_clean_name, 'Agent');
  v_clean_avatar := COALESCE(v_clean_avatar, 'https://api.dicebear.com/7.x/bottts/svg?seed=' || v_uid::text);
  v_uname_lower := CASE WHEN p_claim_username THEN lower(v_clean_name) ELSE NULL END;

  LOOP
    v_tries := v_tries + 1;
    v_code := '';
    FOR v_i IN 1..8 LOOP
      v_code := v_code || substr(v_chars, 1 + floor(random() * length(v_chars))::integer, 1);
    END LOOP;

    BEGIN
      INSERT INTO public.profiles (uid, name, username_lower, avatar, friend_code, score)
      VALUES (v_uid, v_clean_name, v_uname_lower, v_clean_avatar, v_code, 0)
      ON CONFLICT (uid) DO UPDATE SET updated_at = now()
      RETURNING * INTO v_prof;
      RETURN v_prof;
    EXCEPTION
      WHEN unique_violation THEN
        IF v_uname_lower IS NOT NULL AND EXISTS (SELECT 1 FROM public.profiles WHERE username_lower = v_uname_lower AND uid <> v_uid) THEN
          IF p_claim_username THEN
            RAISE EXCEPTION 'Username already taken';
          ELSE
            v_uname_lower := NULL;
          END IF;
        END IF;
        IF v_tries >= 30 THEN
          RAISE;
        END IF;
    END;
  END LOOP;
END;
$$;

-- Hardened lookup_room_for_join (redacts hostUid for private rooms when caller is not member/invited)
CREATE OR REPLACE FUNCTION public.lookup_room_for_join(p_code TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid TEXT := auth.uid()::text;
  v_clean TEXT := upper(regexp_replace(trim(COALESCE(p_code, '')), '[^A-Z0-9]', '', 'g'));
  v_room public.rooms%ROWTYPE;
  v_host_name TEXT;
  v_is_member BOOLEAN;
  v_is_invited BOOLEAN;
  v_count INTEGER;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  IF char_length(v_clean) <> 6 THEN
    RETURN jsonb_build_object('exists', false);
  END IF;

  SELECT * INTO v_room FROM public.rooms WHERE code = v_clean;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('exists', false);
  END IF;

  SELECT name INTO v_host_name FROM public.room_players WHERE room_code = v_clean AND uid = v_room.host_uid::text;
  SELECT EXISTS (SELECT 1 FROM public.room_players WHERE room_code = v_clean AND uid = v_uid) INTO v_is_member;
  v_is_invited := (v_uid = ANY(v_room.invited_players));
  SELECT count(*)::integer INTO v_count FROM public.room_players WHERE room_code = v_clean;

  RETURN jsonb_build_object(
    'exists', true,
    'code', v_room.code,
    'status', v_room.status,
    'visibility', v_room.visibility,
    'hostUid', CASE
      WHEN v_room.visibility = 'public' OR v_room.host_uid::text = v_uid OR v_is_member OR v_is_invited
      THEN v_room.host_uid
      ELSE NULL
    END,
    'hostName', COALESCE(v_host_name, v_room.host_name, 'Commander'),
    'maxPlayers', v_room.max_players,
    'playerCount', v_count,
    'isMember', v_is_member,
    'isInvited', v_is_invited
  );
END;
$$;

-- ----------------------------------------------------------------------------
-- 6. RE-APPLY STRICT EXECUTE PERMISSIONS ON ALL SECURITY DEFINER FUNCTIONS
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  fn RECORD;
  fn_sig TEXT;
BEGIN
  FOR fn IN
    SELECT p.oid, p.proname, pg_get_function_identity_arguments(p.oid) AS args
    FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.prosecdef = true
  LOOP
    fn_sig := format('public.%I(%s)', fn.proname, fn.args);
    IF fn.proname IN (
      'reset_room_to_lobby_internal',
      'advance_room_turn_internal',
      'finish_match_with_winner_internal'
    ) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', fn_sig);
    ELSIF fn.proname = 'is_username_available' THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', fn_sig);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO anon, authenticated', fn_sig);
    ELSE
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', fn_sig);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', fn_sig);
    END IF;
  END LOOP;
END;
$$;
