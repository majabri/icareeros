-- ============================================================
-- iCareerOS: Enforce invite-only signup at the database layer
-- Migration: 20261126164945_enforce_invite_only_signup.sql
-- Description: The `invite_only_enrollment` feature flag (added by
--   20260412000000_invite_only_enrollment.sql) has been `enabled = true`
--   since 2026-04-28 but nothing has ever read it — AuthForm.tsx calls
--   supabase.auth.signUp() straight from the browser, and the same is
--   true for OAuth sign-up. Registration has been open the whole time.
--
--   This closes it at the one place every signup path (password,
--   OAuth, magic link) must pass through: an INSERT into auth.users.
--   A BEFORE INSERT trigger blocks the row unless either:
--     (a) the flag is off (fail-open if the flag row is ever missing), or
--     (b) the new user was created via the Admin API
--         (supabase.auth.admin.inviteUserByEmail / createUser), which
--         sets invited_at and is how an operator adds someone directly
--         without going through the public.invitations table, or
--     (c) a pending, unexpired row in public.invitations has
--         invitee_email matching the new user's email (case-insensitive).
--
--   Existing rows are untouched — this only gates new INSERTs, so all
--   8 current users keep logging in exactly as before.
--
-- Rollback: DROP TRIGGER trg_enforce_invite_only_signup ON auth.users;
--           DROP FUNCTION public.enforce_invite_only_signup();
--   (Or, to keep the trigger but reopen signups, flip the flag:
--    UPDATE public.feature_flags SET enabled = false
--    WHERE key = 'invite_only_enrollment';)
-- ============================================================

CREATE OR REPLACE FUNCTION public.enforce_invite_only_signup()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_enabled   BOOLEAN;
  v_has_invite BOOLEAN;
BEGIN
  -- Admin API invites (supabase.auth.admin.inviteUserByEmail / createUser
  -- with email_confirm) set invited_at; let operators add people directly
  -- without first creating a public.invitations row.
  IF NEW.invited_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  SELECT enabled INTO v_enabled
  FROM public.feature_flags
  WHERE key = 'invite_only_enrollment';

  IF COALESCE(v_enabled, FALSE) IS NOT TRUE THEN
    RETURN NEW;
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.invitations
    WHERE status = 'pending'
      AND expires_at > now()
      AND invitee_email IS NOT NULL
      AND lower(invitee_email) = lower(NEW.email)
  ) INTO v_has_invite;

  IF NOT v_has_invite THEN
    RAISE EXCEPTION 'invite_required'
      USING
        ERRCODE = 'P0001',
        MESSAGE = 'iCareerOS is invite-only right now. Ask for an invite, or sign in if you already have an account.';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_enforce_invite_only_signup ON auth.users;

CREATE TRIGGER trg_enforce_invite_only_signup
  BEFORE INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_invite_only_signup();
