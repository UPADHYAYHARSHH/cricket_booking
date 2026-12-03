-- Run this in your Supabase SQL Editor:
-- https://supabase.com/dashboard/project/_/sql
--
-- This script fixes the PGRST203 "Could not choose the best candidate function" error
-- by dropping older overloaded versions of upsert_user_profile, ensuring required columns exist,
-- and creating a single robust function that supports username, photo_url, and null/empty DOB.

-- 1. Ensure required columns exist on the users table
DO $$ 
BEGIN
    IF NOT EXISTS (
        SELECT 1 
        FROM information_schema.columns 
        WHERE table_schema='public' 
          AND table_name='users' 
          AND column_name='username'
    ) THEN
        ALTER TABLE public.users ADD COLUMN username TEXT;
    END IF;

    IF NOT EXISTS (
        SELECT 1 
        FROM information_schema.columns 
        WHERE table_schema='public' 
          AND table_name='users' 
          AND column_name='photo_url'
    ) THEN
        ALTER TABLE public.users ADD COLUMN photo_url TEXT;
    END IF;
END $$;

-- 2. Drop all previous overloaded versions to eliminate function ambiguity (PGRST203)
DROP FUNCTION IF EXISTS public.upsert_user_profile(TEXT, TEXT, TEXT, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.upsert_user_profile(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.upsert_user_profile(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT);

-- 3. Create the single authoritative RPC function with safe defaults and null-safe DOB conversion
CREATE OR REPLACE FUNCTION public.upsert_user_profile(
    p_id TEXT,
    p_name TEXT,
    p_email TEXT DEFAULT '',
    p_gender TEXT DEFAULT '',
    p_dob TEXT DEFAULT NULL,
    p_username TEXT DEFAULT NULL,
    p_photo_url TEXT DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    INSERT INTO public.users (id, name, email, gender, dob, username, photo_url, updated_at)
    VALUES (
        p_id,
        p_name,
        p_email,
        p_gender,
        CASE WHEN p_dob IS NULL OR trim(p_dob) = '' THEN NULL ELSE p_dob::timestamptz END,
        NULLIF(trim(p_username), ''),
        p_photo_url,
        now()
    )
    ON CONFLICT (id) DO UPDATE SET
        name = EXCLUDED.name,
        email = COALESCE(NULLIF(EXCLUDED.email, ''), public.users.email),
        gender = COALESCE(NULLIF(EXCLUDED.gender, ''), public.users.gender),
        dob = COALESCE(EXCLUDED.dob, public.users.dob),
        username = COALESCE(NULLIF(trim(EXCLUDED.username), ''), public.users.username),
        photo_url = COALESCE(EXCLUDED.photo_url, public.users.photo_url),
        updated_at = now();
END;
$$;

-- 4. Grant execute permissions to anon and authenticated callers
GRANT EXECUTE ON FUNCTION public.upsert_user_profile(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) TO anon;
GRANT EXECUTE ON FUNCTION public.upsert_user_profile(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) TO authenticated;
