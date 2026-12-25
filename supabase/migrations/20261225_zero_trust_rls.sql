-- ============================================================================
-- KATA Zero-Trust Security Migration
-- Project: KATA Database (giujjvqagbmsxvzygjxf)
-- Idempotent migration: safe to re-run in Supabase SQL Editor.
-- ============================================================================

-- 1. Enable pgcrypto for secure PIN hashing (bcrypt)
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- 2. Fix function_search_path_mutable warning on public.check_ghost_restaurant()
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'check_ghost_restaurant'
      AND p.pronargs = 0
  ) THEN
    EXECUTE 'ALTER FUNCTION public.check_ghost_restaurant() SET search_path = public, pg_temp';
  END IF;
END $$;

-- 3. Add secure auth bridge columns to public.users
ALTER TABLE public.users
  ADD COLUMN IF NOT EXISTS auth_id uuid UNIQUE,
  ADD COLUMN IF NOT EXISTS pin_hash text;

-- Migrate any existing plaintext pin_code into bcrypt pin_hash and clear plaintext
UPDATE public.users
SET
  pin_hash = crypt(pin_code, gen_salt('bf')),
  pin_code = NULL
WHERE pin_code IS NOT NULL
  AND pin_code <> ''
  AND pin_hash IS NULL;

-- 4. Helper functions (SECURITY DEFINER with locked search_path)
-- Returns the secret_id (text) associated with the current authenticated user
CREATE OR REPLACE FUNCTION public.current_user_secret_id()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT secret_id
  FROM public.users
  WHERE auth_id = auth.uid()
  LIMIT 1;
$$;

-- Returns true if the current authenticated user has is_admin = true
CREATE OR REPLACE FUNCTION public.is_current_user_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(
    (SELECT is_admin FROM public.users WHERE auth_id = auth.uid() LIMIT 1),
    false
  );
$$;

REVOKE ALL ON FUNCTION public.current_user_secret_id() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_current_user_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_user_secret_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_current_user_admin() TO authenticated;

-- 5. Secure RPCs for username + PIN auth bridge (no plaintext PIN leaves DB)
CREATE OR REPLACE FUNCTION public.register_user(p_username text, p_pin text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_auth_id uuid := auth.uid();
  v_upper_username text := upper(trim(p_username));
  v_new_secret_id text := gen_random_uuid()::text;
BEGIN
  IF v_auth_id IS NULL THEN
    RAISE EXCEPTION 'Sessione non autenticata. Riprova.';
  END IF;

  IF length(v_upper_username) < 2 THEN
    RAISE EXCEPTION 'Il nome deve avere almeno 2 caratteri.';
  END IF;

  IF length(COALESCE(p_pin, '')) < 4 THEN
    RAISE EXCEPTION 'Inserisci un PIN di almeno 4 caratteri.';
  END IF;

  IF EXISTS (SELECT 1 FROM public.users WHERE username = v_upper_username) THEN
    RAISE EXCEPTION 'USERNAME_TAKEN';
  END IF;

  -- Unbind this auth_id from any previous profile if reused
  UPDATE public.users SET auth_id = NULL WHERE auth_id = v_auth_id;

  INSERT INTO public.users (username, pin_code, pin_hash, secret_id, auth_id, is_admin)
  VALUES (v_upper_username, NULL, crypt(p_pin, gen_salt('bf')), v_new_secret_id, v_auth_id, false);

  RETURN jsonb_build_object(
    'username', v_upper_username,
    'secret_id', v_new_secret_id,
    'avatar', NULL,
    'is_admin', false
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.login_user(p_username text, p_pin text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_auth_id uuid := auth.uid();
  v_upper_username text := upper(trim(p_username));
  v_user record;
BEGIN
  IF v_auth_id IS NULL THEN
    RAISE EXCEPTION 'Sessione non autenticata. Riprova.';
  END IF;

  SELECT username, secret_id, avatar, is_admin, pin_hash, pin_code
  INTO v_user
  FROM public.users
  WHERE username = v_upper_username
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  -- Verify against bcrypt pin_hash (or migrate legacy plaintext if still present)
  IF v_user.pin_hash IS NOT NULL THEN
    IF crypt(p_pin, v_user.pin_hash) <> v_user.pin_hash THEN
      RETURN NULL;
    END IF;
  ELSIF v_user.pin_code IS NOT NULL AND v_user.pin_code = p_pin THEN
    UPDATE public.users
    SET pin_hash = crypt(p_pin, gen_salt('bf')), pin_code = NULL
    WHERE secret_id = v_user.secret_id;
  ELSE
    RETURN NULL;
  END IF;

  -- Bind current Supabase Auth session UID to this user row
  UPDATE public.users SET auth_id = NULL WHERE auth_id = v_auth_id AND secret_id <> v_user.secret_id;
  UPDATE public.users SET auth_id = v_auth_id WHERE secret_id = v_user.secret_id;

  RETURN jsonb_build_object(
    'username', v_user.username,
    'secret_id', v_user.secret_id,
    'avatar', v_user.avatar,
    'is_admin', COALESCE(v_user.is_admin, false)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.delete_my_account(p_pin text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_auth_id uuid := auth.uid();
  v_user record;
BEGIN
  IF v_auth_id IS NULL THEN
    RAISE EXCEPTION 'Sessione non autenticata.';
  END IF;

  SELECT secret_id, pin_hash, pin_code
  INTO v_user
  FROM public.users
  WHERE auth_id = v_auth_id
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  IF v_user.pin_hash IS NOT NULL THEN
    IF crypt(p_pin, v_user.pin_hash) <> v_user.pin_hash THEN
      RETURN false;
    END IF;
  ELSIF v_user.pin_code IS NOT NULL AND v_user.pin_code = p_pin THEN
    NULL;
  ELSE
    RETURN false;
  END IF;

  DELETE FROM public.review_likes WHERE user_id = v_user.secret_id;
  DELETE FROM public.user_favorites WHERE user_id = v_user.secret_id;
  DELETE FROM public.restaurant_photos WHERE user_id = v_user.secret_id;
  DELETE FROM public.reviews WHERE user_id = v_user.secret_id;
  DELETE FROM public.users WHERE secret_id = v_user.secret_id;

  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.register_user(text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.login_user(text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.delete_my_account(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.register_user(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.login_user(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.delete_my_account(text) TO authenticated;

-- 6. Revoke ALL unintended anon access on public tables
REVOKE ALL ON TABLE public.users FROM anon;
REVOKE ALL ON TABLE public.restaurants FROM anon;
REVOKE ALL ON TABLE public.restaurant_photos FROM anon;
REVOKE ALL ON TABLE public.reviews FROM anon;
REVOKE ALL ON TABLE public.review_likes FROM anon;
REVOKE ALL ON TABLE public.user_favorites FROM anon;

-- Column-level protection on public.users:
-- authenticated users can NEVER SELECT pin_code, pin_hash, or auth_id directly.
REVOKE SELECT ON TABLE public.users FROM authenticated;
GRANT SELECT (username, secret_id, avatar, is_admin, created_at) ON TABLE public.users TO authenticated;
GRANT UPDATE (avatar) ON TABLE public.users TO authenticated;

-- 7. Enable Row-Level Security (RLS) on all 6 tables
ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.restaurants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.restaurant_photos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reviews ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.review_likes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_favorites ENABLE ROW LEVEL SECURITY;

-- 8. Drop ALL existing policies on the 6 public tables (removes legacy {public} policies)
DO $$
DECLARE
  pol record;
BEGIN
  FOR pol IN
    SELECT schemaname, tablename, policyname
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('users', 'restaurants', 'restaurant_photos', 'reviews', 'review_likes', 'user_favorites')
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON %I.%I', pol.policyname, pol.schemaname, pol.tablename);
  END LOOP;
END $$;

-- 9. Strict least-privilege RLS policies (authenticated only)

-- public.users
CREATE POLICY "users_select_authenticated"
  ON public.users FOR SELECT
  TO authenticated
  USING (true);

CREATE POLICY "users_update_own"
  ON public.users FOR UPDATE
  TO authenticated
  USING (auth_id = auth.uid())
  WITH CHECK (auth_id = auth.uid());

-- public.restaurants
CREATE POLICY "restaurants_select_authenticated"
  ON public.restaurants FOR SELECT
  TO authenticated
  USING (true);

CREATE POLICY "restaurants_insert_authenticated"
  ON public.restaurants FOR INSERT
  TO authenticated
  WITH CHECK (true);

CREATE POLICY "restaurants_update_admin"
  ON public.restaurants FOR UPDATE
  TO authenticated
  USING (public.is_current_user_admin())
  WITH CHECK (public.is_current_user_admin());

CREATE POLICY "restaurants_delete_admin"
  ON public.restaurants FOR DELETE
  TO authenticated
  USING (public.is_current_user_admin());

-- public.restaurant_photos
CREATE POLICY "restaurant_photos_select_authenticated"
  ON public.restaurant_photos FOR SELECT
  TO authenticated
  USING (true);

CREATE POLICY "restaurant_photos_insert_own"
  ON public.restaurant_photos FOR INSERT
  TO authenticated
  WITH CHECK (user_id = public.current_user_secret_id());

CREATE POLICY "restaurant_photos_delete_own_or_admin"
  ON public.restaurant_photos FOR DELETE
  TO authenticated
  USING (user_id = public.current_user_secret_id() OR public.is_current_user_admin());

-- public.reviews
CREATE POLICY "reviews_select_authenticated"
  ON public.reviews FOR SELECT
  TO authenticated
  USING (true);

CREATE POLICY "reviews_insert_own"
  ON public.reviews FOR INSERT
  TO authenticated
  WITH CHECK (user_id = public.current_user_secret_id());

CREATE POLICY "reviews_update_own"
  ON public.reviews FOR UPDATE
  TO authenticated
  USING (user_id = public.current_user_secret_id())
  WITH CHECK (user_id = public.current_user_secret_id());

CREATE POLICY "reviews_delete_own_or_admin"
  ON public.reviews FOR DELETE
  TO authenticated
  USING (user_id = public.current_user_secret_id() OR public.is_current_user_admin());

-- public.review_likes
CREATE POLICY "review_likes_select_authenticated"
  ON public.review_likes FOR SELECT
  TO authenticated
  USING (true);

CREATE POLICY "review_likes_insert_own"
  ON public.review_likes FOR INSERT
  TO authenticated
  WITH CHECK (user_id = public.current_user_secret_id());

CREATE POLICY "review_likes_delete_own"
  ON public.review_likes FOR DELETE
  TO authenticated
  USING (user_id = public.current_user_secret_id());

-- public.user_favorites
CREATE POLICY "user_favorites_select_own"
  ON public.user_favorites FOR SELECT
  TO authenticated
  USING (user_id = public.current_user_secret_id());

CREATE POLICY "user_favorites_insert_own"
  ON public.user_favorites FOR INSERT
  TO authenticated
  WITH CHECK (user_id = public.current_user_secret_id());

CREATE POLICY "user_favorites_delete_own"
  ON public.user_favorites FOR DELETE
  TO authenticated
  USING (user_id = public.current_user_secret_id());

-- 10. Fix storage.objects policies for avatars and gallery (eliminates public_bucket_allows_listing)
-- Note: Direct public URL downloads (/storage/v1/object/public/...) continue to work
-- without a broad SELECT policy on storage.objects.
DO $$
DECLARE
  pol record;
BEGIN
  FOR pol IN
    SELECT policyname
    FROM pg_policies
    WHERE schemaname = 'storage'
      AND tablename = 'objects'
      AND (
        policyname ILIKE '%avatar%'
        OR policyname ILIKE '%gallery%'
        OR qual ILIKE '%avatars%'
        OR qual ILIKE '%gallery%'
        OR with_check ILIKE '%avatars%'
        OR with_check ILIKE '%gallery%'
      )
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON storage.objects', pol.policyname);
  END LOOP;
END $$;

CREATE POLICY "avatars_insert_authenticated"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (bucket_id = 'avatars');

CREATE POLICY "avatars_update_authenticated"
  ON storage.objects FOR UPDATE
  TO authenticated
  USING (bucket_id = 'avatars' AND owner = auth.uid())
  WITH CHECK (bucket_id = 'avatars' AND owner = auth.uid());

CREATE POLICY "avatars_delete_authenticated"
  ON storage.objects FOR DELETE
  TO authenticated
  USING (bucket_id = 'avatars' AND owner = auth.uid());

CREATE POLICY "gallery_insert_authenticated"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (bucket_id = 'gallery');

CREATE POLICY "gallery_update_authenticated"
  ON storage.objects FOR UPDATE
  TO authenticated
  USING (bucket_id = 'gallery' AND owner = auth.uid())
  WITH CHECK (bucket_id = 'gallery' AND owner = auth.uid());

CREATE POLICY "gallery_delete_authenticated"
  ON storage.objects FOR DELETE
  TO authenticated
  USING (bucket_id = 'gallery' AND owner = auth.uid());
