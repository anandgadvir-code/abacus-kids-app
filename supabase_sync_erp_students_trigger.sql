-- ============================================================================
-- Automatic Real-Time Multi-Academy Sync:
--   ERP `public.students` (+ `public.classes`)  --->  `public.kids_students`
-- ============================================================================
-- Handles BOTH:
--   1. INSERT of new Nursery / LKG / UKG students in ANY academy/school
--   2. UPDATE of student class_id, student_name, admission_no, mobile, or status
-- Plus a safe one-time backfill at the bottom for existing missing students.
--
-- Run this once in the Supabase SQL Editor.

-- ----------------------------------------------------------------------------
-- 1. Normalize ERP class_name / class_id to 'Nursery', 'LKG', or 'UKG'
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.normalize_kids_class_name(
    p_class_name TEXT,
    p_class_id TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_combined TEXT;
BEGIN
    v_combined := LOWER(
        REGEXP_REPLACE(
            COALESCE(NULLIF(TRIM(p_class_name), ''), TRIM(p_class_id), ''),
            '[\s._-]+',
            '',
            'g'
        )
    );

    IF v_combined LIKE '%nursery%' OR v_combined = 'nur' THEN
        RETURN 'Nursery';
    ELSIF v_combined LIKE '%lkg%' OR v_combined LIKE '%lowerkg%' THEN
        RETURN 'LKG';
    ELSIF v_combined LIKE '%ukg%' OR v_combined LIKE '%upperkg%' THEN
        RETURN 'UKG';
    END IF;

    RETURN NULL;
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Dynamically map ANY ERP school_id -> Kids App (school_id, udise_code, school_name)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.resolve_kids_school_meta(p_erp_school_id TEXT)
RETURNS TABLE(kids_school_id TEXT, udise_code TEXT, school_name TEXT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
AS $$
DECLARE
    v_raw TEXT := TRIM(COALESCE(p_erp_school_id, ''));
    v_low TEXT := LOWER(v_raw);
    v_udise TEXT := NULL;
    v_name TEXT := NULL;
BEGIN
    IF v_low IN ('the-abacus-academy', 'abacus', 'taa', '08150803534', 'default_school', '') THEN
        RETURN QUERY SELECT 'the-abacus-academy'::TEXT, '08150803534'::TEXT, 'The Abacus Academy'::TEXT;
        RETURN;
    END IF;

    IF v_low IN ('gr-children-academy', 'gr_academy', 'gr_children_academy', 'grca', '08150803535') THEN
        RETURN QUERY SELECT 'gr-children-academy'::TEXT, '08150803535'::TEXT, 'GR Children Academy'::TEXT;
        RETURN;
    END IF;

    -- Extract UDISE digits if school_id uses pattern like 'school-08150200201' or is purely numeric
    IF v_raw ~ '^school-\d+$' THEN
        v_udise := SUBSTRING(v_raw FROM '^school-(\d+)$');
    ELSIF v_raw ~ '^\d{6,15}$' THEN
        v_udise := v_raw;
    END IF;

    -- Dynamically look up UDISE & School Name from public.udise_accounts if present
    IF to_regclass('public.udise_accounts') IS NOT NULL THEN
        SELECT ua.udise_code, ua.school_name
        INTO v_udise, v_name
        FROM public.udise_accounts ua
        WHERE LOWER(TRIM(ua.school_id)) = v_low
           OR (v_udise IS NOT NULL AND TRIM(ua.udise_code) = v_udise)
        ORDER BY CASE WHEN ua.role = 'principal' THEN 0 ELSE 1 END
        LIMIT 1;
    END IF;

    -- Dynamically look up School Name / Code from public.school_settings if present
    IF to_regclass('public.school_settings') IS NOT NULL THEN
        SELECT
            COALESCE(NULLIF(TRIM(v_name), ''), NULLIF(TRIM(ss.school_name), '')),
            COALESCE(
                NULLIF(TRIM(v_udise), ''),
                CASE WHEN TRIM(COALESCE(ss.school_code, '')) ~ '^\d{6,15}$' THEN TRIM(ss.school_code) ELSE NULL END
            )
        INTO v_name, v_udise
        FROM public.school_settings ss
        WHERE LOWER(TRIM(ss.school_id)) = v_low
        LIMIT 1;
    END IF;

    -- Dynamically look up School Name from public.school_subscriptions if present
    IF (v_name IS NULL OR TRIM(v_name) = '') AND v_udise IS NOT NULL AND to_regclass('public.school_subscriptions') IS NOT NULL THEN
        SELECT NULLIF(TRIM(sub.school_name), '')
        INTO v_name
        FROM public.school_subscriptions sub
        WHERE TRIM(sub.udise_code) = v_udise
        LIMIT 1;
    END IF;

    IF v_udise IS NULL OR TRIM(v_udise) = '' THEN
        v_udise := v_raw;
    END IF;

    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        v_name := INITCAP(REPLACE(REPLACE(v_raw, '-', ' '), '_', ' '));
    END IF;

    RETURN QUERY SELECT v_raw, v_udise, v_name;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. Trigger Function: Auto-Insert & Auto-Update public.kids_students
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_erp_student_to_kids_students()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
    v_erp_class_name TEXT;
    v_kids_class TEXT;
    v_login_id TEXT;
    v_old_login_id TEXT;
    v_mob10 TEXT;
    v_kids_school_id TEXT;
    v_udise_code TEXT;
    v_school_name TEXT;
    v_student_name TEXT;
    v_default_password_hash TEXT := '03ac674216f3e15c761ee1a5e255f067953623c8b388b4459e13f978d7c846f4'; -- SHA-256('1234')
    v_is_active BOOLEAN;
    v_updated_count INTEGER := 0;
BEGIN
    v_is_active := (COALESCE(LOWER(TRIM(NEW.status)), 'active') = 'active');
    v_login_id := TRIM(COALESCE(NEW.admission_no::TEXT, ''));
    IF v_login_id = '' THEN
        v_login_id := RIGHT(REGEXP_REPLACE(COALESCE(NEW.mobile, ''), '\D', '', 'g'), 10);
    END IF;
    IF v_login_id = '' THEN
        RETURN NEW;
    END IF;

    v_old_login_id := CASE WHEN TG_OP = 'UPDATE' THEN TRIM(COALESCE(OLD.admission_no::TEXT, '')) ELSE '' END;
    v_mob10 := RIGHT(REGEXP_REPLACE(COALESCE(NEW.mobile, ''), '\D', '', 'g'), 10);
    v_student_name := COALESCE(NULLIF(TRIM(NEW.student_name), ''), 'Student');

    SELECT m.kids_school_id, m.udise_code, m.school_name
    INTO v_kids_school_id, v_udise_code, v_school_name
    FROM public.resolve_kids_school_meta(NEW.school_id) m;

    SELECT c.class_name INTO v_erp_class_name
    FROM public.classes c
    WHERE c.id = NEW.class_id
    LIMIT 1;

    v_kids_class := public.normalize_kids_class_name(v_erp_class_name, NEW.class_id);

    -- First, update any existing kids_students row for this student within the same school
    IF v_kids_class IS NOT NULL AND v_is_active THEN
        UPDATE public.kids_students ks
        SET login_id = CASE
                WHEN NOT EXISTS (
                    SELECT 1 FROM public.kids_students k2
                    WHERE LOWER(TRIM(k2.login_id)) = LOWER(v_login_id)
                      AND k2.id <> ks.id
                ) THEN v_login_id
                ELSE ks.login_id
            END,
            student_class = v_kids_class,
            student_name = v_student_name,
            school_id = v_kids_school_id,
            school_name = v_school_name,
            udise_code = v_udise_code,
            updated_at = NOW()
        WHERE (
            LOWER(TRIM(ks.login_id)) = LOWER(v_login_id)
            OR (v_old_login_id <> '' AND LOWER(TRIM(ks.login_id)) = LOWER(v_old_login_id))
            OR (v_mob10 <> '' AND LENGTH(v_mob10) = 10 AND RIGHT(REGEXP_REPLACE(ks.login_id, '\D', '', 'g'), 10) = v_mob10)
        )
        AND (
            LOWER(TRIM(ks.school_id)) = LOWER(v_kids_school_id)
            OR LOWER(TRIM(ks.school_id)) = LOWER(TRIM(COALESCE(NEW.school_id, '')))
            OR TRIM(COALESCE(ks.udise_code, '')) = v_udise_code
            OR (v_kids_school_id = 'the-abacus-academy' AND ks.school_id IN ('the-abacus-academy', 'abacus', 'TAA'))
            OR (v_kids_school_id = 'gr-children-academy' AND ks.school_id IN ('gr-children-academy', 'gr_academy', 'GRCA'))
        );
        GET DIAGNOSTICS v_updated_count = ROW_COUNT;
    ELSE
        -- Student promoted above UKG (e.g. Class 1) or deactivated: keep existing record safe without violating CHECK constraint
        UPDATE public.kids_students ks
        SET student_name = v_student_name,
            updated_at = NOW()
        WHERE (
            LOWER(TRIM(ks.login_id)) = LOWER(v_login_id)
            OR (v_old_login_id <> '' AND LOWER(TRIM(ks.login_id)) = LOWER(v_old_login_id))
        )
        AND (
            LOWER(TRIM(ks.school_id)) = LOWER(v_kids_school_id)
            OR LOWER(TRIM(ks.school_id)) = LOWER(TRIM(COALESCE(NEW.school_id, '')))
            OR TRIM(COALESCE(ks.udise_code, '')) = v_udise_code
        );
        GET DIAGNOSTICS v_updated_count = ROW_COUNT;
    END IF;

    -- Second, if student does NOT exist in kids_students yet and is active in Nursery / LKG / UKG, auto-INSERT
    IF v_updated_count = 0 AND v_kids_class IN ('Nursery', 'LKG', 'UKG') AND v_is_active THEN
        INSERT INTO public.kids_students (
            udise_code,
            login_id,
            password_hash,
            student_name,
            student_class,
            school_id,
            school_name,
            points,
            stars,
            badges,
            tasks_completed,
            created_at,
            updated_at
        )
        VALUES (
            v_udise_code,
            v_login_id,
            v_default_password_hash,
            v_student_name,
            v_kids_class,
            v_kids_school_id,
            v_school_name,
            0.0,
            0.0,
            '[]'::jsonb,
            '[]'::jsonb,
            NOW(),
            NOW()
        )
        ON CONFLICT (login_id) DO NOTHING;
    END IF;

    RETURN NEW;
EXCEPTION
    WHEN OTHERS THEN
        -- Never block ERP student INSERT/UPDATE if kids_students sync hits an unexpected constraint
        RAISE WARNING 'sync_erp_student_to_kids_students skipped for %: %', COALESCE(NEW.admission_no, NEW.id::TEXT), SQLERRM;
        RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_erp_student_to_kids ON public.students;
CREATE TRIGGER trg_sync_erp_student_to_kids
AFTER INSERT OR UPDATE OF class_id, student_name, admission_no, mobile, school_id, status
ON public.students
FOR EACH ROW
EXECUTE FUNCTION public.sync_erp_student_to_kids_students();

-- ----------------------------------------------------------------------------
-- 4. One-Time Backfill: Sync & Insert Missing Nursery/LKG/UKG Students Across ALL Academies
-- ----------------------------------------------------------------------------

-- 4a. Update existing kids_students rows whose class or name changed in ERP
UPDATE public.kids_students ks
SET student_class = mapped.norm_class,
    student_name = mapped.student_name,
    school_id = mapped.kids_school_id,
    school_name = mapped.school_name,
    udise_code = mapped.udise_code,
    updated_at = NOW()
FROM (
    SELECT
        s.school_id AS erp_school_id,
        m.kids_school_id,
        m.udise_code,
        m.school_name,
        TRIM(COALESCE(s.admission_no::TEXT, '')) AS admission_no,
        RIGHT(REGEXP_REPLACE(COALESCE(s.mobile, ''), '\D', '', 'g'), 10) AS mob10,
        COALESCE(NULLIF(TRIM(s.student_name), ''), 'Student') AS student_name,
        public.normalize_kids_class_name(c.class_name, s.class_id) AS norm_class
    FROM public.students s
    LEFT JOIN public.classes c ON c.id = s.class_id
    CROSS JOIN LATERAL public.resolve_kids_school_meta(s.school_id) m
    WHERE COALESCE(LOWER(TRIM(s.status)), 'active') = 'active'
) AS mapped
WHERE mapped.norm_class IN ('Nursery', 'LKG', 'UKG')
  AND (
      (mapped.admission_no <> '' AND LOWER(TRIM(ks.login_id)) = LOWER(mapped.admission_no))
      OR (LENGTH(mapped.mob10) = 10
          AND RIGHT(REGEXP_REPLACE(ks.login_id, '\D', '', 'g'), 10) = mapped.mob10)
  )
  AND (
      LOWER(TRIM(ks.school_id)) = LOWER(mapped.kids_school_id)
      OR LOWER(TRIM(ks.school_id)) = LOWER(TRIM(COALESCE(mapped.erp_school_id, '')))
      OR TRIM(COALESCE(ks.udise_code, '')) = mapped.udise_code
      OR (mapped.kids_school_id = 'the-abacus-academy' AND ks.school_id IN ('the-abacus-academy', 'abacus', 'TAA'))
      OR (mapped.kids_school_id = 'gr-children-academy' AND ks.school_id IN ('gr-children-academy', 'gr_academy', 'GRCA'))
  )
  AND (
      ks.student_class IS DISTINCT FROM mapped.norm_class
      OR ks.student_name IS DISTINCT FROM mapped.student_name
  );

-- 4b. Insert all missing active Nursery / LKG / UKG students across ALL academies
INSERT INTO public.kids_students (
    udise_code,
    login_id,
    password_hash,
    student_name,
    student_class,
    school_id,
    school_name,
    points,
    stars,
    badges,
    tasks_completed,
    created_at,
    updated_at
)
SELECT
    m.udise_code,
    TRIM(COALESCE(NULLIF(TRIM(s.admission_no::TEXT), ''), RIGHT(REGEXP_REPLACE(COALESCE(s.mobile, ''), '\D', '', 'g'), 10))) AS login_id,
    '03ac674216f3e15c761ee1a5e255f067953623c8b388b4459e13f978d7c846f4' AS password_hash, -- default password '1234'
    COALESCE(NULLIF(TRIM(s.student_name), ''), 'Student') AS student_name,
    public.normalize_kids_class_name(c.class_name, s.class_id) AS student_class,
    m.kids_school_id,
    m.school_name,
    0.0,
    0.0,
    '[]'::jsonb,
    '[]'::jsonb,
    NOW(),
    NOW()
FROM public.students s
LEFT JOIN public.classes c ON c.id = s.class_id
CROSS JOIN LATERAL public.resolve_kids_school_meta(s.school_id) m
WHERE COALESCE(LOWER(TRIM(s.status)), 'active') = 'active'
  AND public.normalize_kids_class_name(c.class_name, s.class_id) IN ('Nursery', 'LKG', 'UKG')
  AND TRIM(COALESCE(NULLIF(TRIM(s.admission_no::TEXT), ''), RIGHT(REGEXP_REPLACE(COALESCE(s.mobile, ''), '\D', '', 'g'), 10))) <> ''
  AND NOT EXISTS (
      SELECT 1
      FROM public.kids_students ks
      WHERE LOWER(TRIM(ks.login_id)) = LOWER(
          TRIM(COALESCE(NULLIF(TRIM(s.admission_no::TEXT), ''), RIGHT(REGEXP_REPLACE(COALESCE(s.mobile, ''), '\D', '', 'g'), 10)))
      )
  )
ON CONFLICT (login_id) DO NOTHING;
