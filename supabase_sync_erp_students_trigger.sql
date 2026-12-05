-- ============================================================================
-- Auto-Sync ERP public.students (class_id -> classes.class_name)
-- into public.kids_students (student_class)
-- ============================================================================
-- Run this once in the Supabase SQL Editor for The Abacus Academy project
-- so that any class change in ERP (`public.students.class_id`) immediately
-- updates `public.kids_students.student_class` in real time.

CREATE OR REPLACE FUNCTION public.normalize_kids_class_name(p_class_name TEXT, p_class_id TEXT DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_combined TEXT;
BEGIN
    v_combined := LOWER(REGEXP_REPLACE(COALESCE(NULLIF(TRIM(p_class_name), ''), TRIM(p_class_id), ''), '[\s._-]+', '', 'g'));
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

CREATE OR REPLACE FUNCTION public.sync_erp_student_to_kids_students()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
    v_erp_class_name TEXT;
    v_kids_class TEXT;
    v_adm TEXT;
    v_mob10 TEXT;
BEGIN
    SELECT c.class_name INTO v_erp_class_name
    FROM public.classes c
    WHERE c.id = NEW.class_id
    LIMIT 1;

    v_kids_class := public.normalize_kids_class_name(v_erp_class_name, NEW.class_id);
    v_adm := LOWER(TRIM(COALESCE(NEW.admission_no, '')));
    v_mob10 := RIGHT(REGEXP_REPLACE(COALESCE(NEW.mobile, ''), '\D', '', 'g'), 10);

    IF v_kids_class IS NOT NULL THEN
        UPDATE public.kids_students ks
        SET student_class = v_kids_class,
            student_name = COALESCE(NULLIF(TRIM(NEW.student_name), ''), ks.student_name),
            updated_at = NOW()
        WHERE (
            (v_adm <> '' AND LOWER(TRIM(ks.login_id)) = v_adm)
            OR (v_mob10 <> '' AND LENGTH(v_mob10) = 10 AND RIGHT(REGEXP_REPLACE(ks.login_id, '\D', '', 'g'), 10) = v_mob10)
        )
        AND (
            ks.school_id = NEW.school_id
            OR (NEW.school_id IN ('the-abacus-academy', 'abacus', 'TAA') AND (ks.udise_code = '08150803534' OR ks.school_id IN ('the-abacus-academy', 'abacus')))
            OR (NEW.school_id IN ('gr-children-academy', 'gr_academy', 'GRCA') AND (ks.udise_code = '08150803535' OR ks.school_id IN ('gr-children-academy', 'gr_academy')))
        )
        AND (
            ks.student_class IS DISTINCT FROM v_kids_class
            OR ks.student_name IS DISTINCT FROM COALESCE(NULLIF(TRIM(NEW.student_name), ''), ks.student_name)
        );
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_erp_student_to_kids ON public.students;
CREATE TRIGGER trg_sync_erp_student_to_kids
AFTER INSERT OR UPDATE OF class_id, student_name, admission_no, mobile, status
ON public.students
FOR EACH ROW
EXECUTE FUNCTION public.sync_erp_student_to_kids_students();

-- One-time backfill for any students whose class was already changed in ERP
UPDATE public.kids_students ks
SET student_class = mapped.norm_class,
    student_name = COALESCE(NULLIF(TRIM(mapped.student_name), ''), ks.student_name),
    updated_at = NOW()
FROM (
    SELECT
        s.school_id,
        s.admission_no,
        s.mobile,
        s.student_name,
        public.normalize_kids_class_name(c.class_name, s.class_id) AS norm_class
    FROM public.students s
    LEFT JOIN public.classes c ON c.id = s.class_id
    WHERE COALESCE(LOWER(s.status), 'active') = 'active'
) AS mapped
WHERE mapped.norm_class IS NOT NULL
  AND (
      (TRIM(COALESCE(mapped.admission_no, '')) <> '' AND LOWER(TRIM(ks.login_id)) = LOWER(TRIM(mapped.admission_no)))
      OR (LENGTH(RIGHT(REGEXP_REPLACE(COALESCE(mapped.mobile, ''), '\D', '', 'g'), 10)) = 10
          AND RIGHT(REGEXP_REPLACE(ks.login_id, '\D', '', 'g'), 10) = RIGHT(REGEXP_REPLACE(mapped.mobile, '\D', '', 'g'), 10))
  )
  AND (
      ks.school_id = mapped.school_id
      OR (mapped.school_id IN ('the-abacus-academy', 'abacus', 'TAA') AND (ks.udise_code = '08150803534' OR ks.school_id IN ('the-abacus-academy', 'abacus')))
      OR (mapped.school_id IN ('gr-children-academy', 'gr_academy', 'GRCA') AND (ks.udise_code = '08150803535' OR ks.school_id IN ('gr-children-academy', 'gr_academy')))
  )
  AND ks.student_class IS DISTINCT FROM mapped.norm_class;
