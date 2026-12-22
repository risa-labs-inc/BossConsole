-- A connector listing may carry its publisher's logo.
--
-- The picture itself is kept here, not in a bucket: the edge function `marketplace-bundle` (route /logo) reads the
-- publisher's file under a strict allowlist, writes its own copy of at most 64 KB and hands that over. Nothing is ever
-- served from the publisher's site, and there is no public address for a logo that has not been approved.
--
-- Every logo waits for a marketplace reviewer, also from trusted publishers and when open publishing is on. An
-- approval holds for one picture on one name, publisher name and set of hosts: when a later version changes any of
-- those, the logo stops showing and goes back to the reviewers. Until then clients draw the built-in or category icon.
BEGIN;

CREATE TABLE public.marketplace_logos (
    id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    listing_id   uuid NOT NULL REFERENCES public.marketplace_listings(id) ON DELETE CASCADE,
    mime         text NOT NULL CHECK (mime IN ('image/svg+xml', 'image/png')),
    -- Base64. Dropped once the logo can no longer be shown; the hash stays for the record.
    data         text CHECK (pg_catalog.char_length(data) <= 87384),
    sha256       text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    -- One neutral ink: clients draw it in their text colour.
    mono         boolean NOT NULL DEFAULT false,
    status       text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected', 'superseded', 'removed')),
    -- What the reviewer saw beside the picture: marketplace_logo_subject of that version.
    subject      jsonb,
    created_by   uuid REFERENCES auth.users(id) ON DELETE SET NULL,
    created_at   timestamptz NOT NULL DEFAULT now(),
    decided_by   uuid REFERENCES auth.users(id) ON DELETE SET NULL,
    decided_at   timestamptz,
    reason       text CHECK (pg_catalog.char_length(reason) <= 500),
    CHECK ((data IS NOT NULL) = (status IN ('pending', 'approved'))),
    CHECK (status <> 'approved' OR subject IS NOT NULL)
);
CREATE UNIQUE INDEX uq_marketplace_logos_open ON public.marketplace_logos (listing_id, status) WHERE status IN ('pending', 'approved');
CREATE INDEX idx_marketplace_logos_listing ON public.marketplace_logos (listing_id, created_at DESC);
CREATE INDEX idx_marketplace_logos_created_by ON public.marketplace_logos (created_by, created_at DESC);
CREATE INDEX idx_marketplace_logos_sha ON public.marketplace_logos (sha256) WHERE status = 'approved';
ALTER TABLE public.marketplace_logos ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.marketplace_logos FROM PUBLIC, anon, authenticated;

-- What a logo speaks for: who the listing says it is and where it connects.
CREATE FUNCTION public.marketplace_logo_subject(v public.marketplace_versions)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT pg_catalog.jsonb_build_object('name', v.name, 'publisher_name', v.publisher_name, 'hosts', COALESCE((
        SELECT pg_catalog.jsonb_agg(DISTINCT h.host ORDER BY h.host) FROM (
            SELECT pg_catalog.lower(pg_catalog.substring(u, '^https://([^/:?#@]+)(?:[:/?#]|$)')) AS host
              FROM pg_catalog.unnest(ARRAY[v.content->>'url', v.manifest->'connector'->>'url', v.manifest->'connector'->>'base_url']) u
            UNION ALL
            SELECT pg_catalog.lower(e) FROM pg_catalog.jsonb_array_elements_text(
                CASE WHEN pg_catalog.jsonb_typeof(v.manifest->'connector'->'egress') = 'array'
                     THEN v.manifest->'connector'->'egress' ELSE '[]'::jsonb END) e
        ) h WHERE h.host IS NOT NULL), '[]'::jsonb));
$$;
REVOKE ALL ON FUNCTION public.marketplace_logo_subject(public.marketplace_versions) FROM PUBLIC, anon, authenticated;

-- Names people know, and the domains their owners answer on.
CREATE FUNCTION public.marketplace_known_brands()
RETURNS TABLE (brand text, domains text[]) LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    VALUES
        ('1Password', ARRAY['1password.com']), ('Airtable', ARRAY['airtable.com']), ('Amazon', ARRAY['amazon.com', 'amazonaws.com', 'aws.dev']),
        ('Anthropic', ARRAY['anthropic.com', 'claude.com', 'claude.ai']), ('Apple', ARRAY['apple.com', 'icloud.com']),
        ('Asana', ARRAY['asana.com']), ('Atlassian', ARRAY['atlassian.com', 'atlassian.net']), ('AWS', ARRAY['amazonaws.com', 'aws.dev', 'amazon.com']),
        ('Azure', ARRAY['azure.com', 'microsoft.com']), ('Bitbucket', ARRAY['bitbucket.org', 'atlassian.com']), ('Box', ARRAY['box.com']),
        ('Calendly', ARRAY['calendly.com']), ('Canva', ARRAY['canva.com']), ('ChatGPT', ARRAY['openai.com', 'chatgpt.com']),
        ('Claude', ARRAY['anthropic.com', 'claude.com', 'claude.ai']), ('ClickUp', ARRAY['clickup.com']), ('Cloudflare', ARRAY['cloudflare.com']),
        ('Confluence', ARRAY['atlassian.com', 'atlassian.net']), ('Context7', ARRAY['context7.com']), ('Datadog', ARRAY['datadoghq.com']),
        ('Discord', ARRAY['discord.com']), ('DocuSign', ARRAY['docusign.com', 'docusign.net']), ('Dropbox', ARRAY['dropbox.com', 'dropboxapi.com']),
        ('Epic Systems', ARRAY['epic.com']), ('Facebook', ARRAY['facebook.com', 'meta.com']), ('Figma', ARRAY['figma.com']),
        ('GitHub', ARRAY['github.com', 'githubcopilot.com']), ('GitLab', ARRAY['gitlab.com']),
        ('Gmail', ARRAY['google.com', 'googleapis.com']), ('Google', ARRAY['google.com', 'googleapis.com']), ('Granola', ARRAY['granola.ai']),
        ('HubSpot', ARRAY['hubspot.com', 'hubapi.com']), ('Hugging Face', ARRAY['huggingface.co']), ('Instagram', ARRAY['instagram.com', 'meta.com']),
        ('Intercom', ARRAY['intercom.com', 'intercom.io']), ('Jira', ARRAY['atlassian.com', 'atlassian.net']), ('Linear', ARRAY['linear.app']),
        ('LinkedIn', ARRAY['linkedin.com']), ('Lucid', ARRAY['lucid.app', 'lucid.co']), ('Meta', ARRAY['meta.com', 'facebook.com']),
        ('Microsoft', ARRAY['microsoft.com', 'office.com', 'azure.com']), ('Miro', ARRAY['miro.com']), ('Monday', ARRAY['monday.com']),
        ('MongoDB', ARRAY['mongodb.com']), ('Netflix', ARRAY['netflix.com']), ('Notion', ARRAY['notion.com', 'notion.so']), ('Okta', ARRAY['okta.com']),
        ('OpenAI', ARRAY['openai.com', 'chatgpt.com']), ('OpenAlex', ARRAY['openalex.org']), ('Open Targets', ARRAY['opentargets.org']),
        ('Oracle', ARRAY['oracle.com']), ('Outlook', ARRAY['microsoft.com', 'office.com']), ('PayPal', ARRAY['paypal.com']),
        ('PostHog', ARRAY['posthog.com']), ('PubMed', ARRAY['nih.gov']), ('RISA Labs', ARRAY['risalabs.ai']), ('Salesforce', ARRAY['salesforce.com', 'force.com']),
        ('Sentry', ARRAY['sentry.io', 'sentry.dev']), ('ServiceNow', ARRAY['servicenow.com', 'service-now.com']),
        ('SharePoint', ARRAY['microsoft.com', 'sharepoint.com']), ('Shopify', ARRAY['shopify.com']), ('Slack', ARRAY['slack.com']),
        ('Snowflake', ARRAY['snowflake.com', 'snowflakecomputing.com']), ('Spotify', ARRAY['spotify.com']), ('Stedi', ARRAY['stedi.com']),
        ('Stripe', ARRAY['stripe.com']), ('Supabase', ARRAY['supabase.com', 'supabase.co']), ('Telegram', ARRAY['telegram.org']),
        ('Trello', ARRAY['trello.com', 'atlassian.com']), ('Twilio', ARRAY['twilio.com']), ('Vercel', ARRAY['vercel.com']),
        ('WhatsApp', ARRAY['whatsapp.com', 'facebook.com', 'meta.com']), ('YouTube', ARRAY['youtube.com', 'google.com', 'googleapis.com']),
        ('Zapier', ARRAY['zapier.com']), ('Zendesk', ARRAY['zendesk.com']), ('Zoom', ARRAY['zoom.us', 'zoom.com']);
$$;
REVOKE ALL ON FUNCTION public.marketplace_known_brands() FROM PUBLIC, anon, authenticated;

-- Reads a name the way an eye does: no case, accents, spacing, Cyrillic or Greek lookalikes, and no digit or sign
-- standing in for a letter. i and l count as one letter, because a capital I does.
CREATE FUNCTION public.marketplace_plain_name(p text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT pg_catalog.regexp_replace(pg_catalog.translate(pg_catalog.regexp_replace(
        pg_catalog.lower(pg_catalog.normalize(COALESCE(p, ''), 'NFKD')), '[\u0300-\u036f\u200b-\u200f\u2060\ufeff]', '', 'g'),
        'авекмнорстухіјѕԁԛѡһӏαβεικνορτυχωıi013457$@|',
        'abekmhopctyxljsdqwhlabelkvoptuxwlloleastsal'), '[^a-z0-9]+', ' ', 'g');
$$;
REVOKE ALL ON FUNCTION public.marketplace_plain_name(text) FROM PUBLIC, anon, authenticated;

-- The known name a listing uses while connecting somewhere that name does not own, or null. A short name must be a word
-- of its own; a longer one counts anywhere, spaced out or joined up.
CREATE FUNCTION public.marketplace_logo_brand(p_slug text, p_subject jsonb)
RETURNS text LANGUAGE sql STABLE SET search_path = '' AS $$
    WITH said AS (
        SELECT public.marketplace_plain_name(t) AS words
        FROM pg_catalog.unnest(ARRAY[p_slug, p_subject->>'name', p_subject->>'publisher_name']) t
    ), hosts AS (
        SELECT h FROM pg_catalog.jsonb_array_elements_text(p_subject->'hosts') h
    )
    SELECT b.brand FROM public.marketplace_known_brands() b
    CROSS JOIN LATERAL (SELECT pg_catalog.btrim(public.marketplace_plain_name(b.brand)) AS plain) k
    WHERE EXISTS (SELECT 1 FROM said s WHERE
            pg_catalog.strpos(' ' || s.words || ' ', ' ' || k.plain || ' ') > 0
            OR (pg_catalog.char_length(k.plain) >= 5
                AND pg_catalog.strpos(pg_catalog.replace(s.words, ' ', ''), pg_catalog.replace(k.plain, ' ', '')) > 0))
      AND (NOT EXISTS (SELECT 1 FROM hosts)
           OR EXISTS (SELECT 1 FROM hosts WHERE NOT EXISTS (
                SELECT 1 FROM pg_catalog.unnest(b.domains) d
                WHERE hosts.h = d OR pg_catalog.right(hosts.h, pg_catalog.char_length(d) + 1) = '.' || d)))
    ORDER BY pg_catalog.char_length(b.brand) DESC, b.brand LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.marketplace_logo_brand(text, jsonb) FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.marketplace_logo_json(g public.marketplace_logos)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT CASE WHEN g.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
        'id', g.id, 'mime', g.mime, 'data', g.data, 'mono', g.mono, 'created_at', g.created_at) END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_logo_json(public.marketplace_logos) FROM PUBLIC, anon, authenticated;

-- The edge function hands over a cleaned picture for the person whose token it checked. Refusals are {"error": code}.
CREATE FUNCTION public.marketplace_logo_submit(p_user uuid, p_slug text, p_mime text, p_data text, p_sha256 text, p_mono boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    l public.marketplace_listings%ROWTYPE;
    live public.marketplace_versions%ROWTYPE;
    g public.marketplace_logos%ROWTYPE;
    new_id uuid;
BEGIN
    -- One person's uploads one at a time, so the daily limit cannot be raced.
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('marketplace_logo:' || COALESCE(p_user::text, ''), 0));
    SELECT * INTO l FROM public.marketplace_listings WHERE slug = p_slug AND publisher_id = p_user FOR UPDATE;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'not_found');
    ELSIF l.kind <> 'connector' THEN
        RETURN pg_catalog.jsonb_build_object('error', 'not_a_connector');
    ELSIF l.status = 'suspended' THEN
        RETURN pg_catalog.jsonb_build_object('error', 'listing_suspended');
    END IF;
    IF p_data IS NULL OR pg_catalog.char_length(p_data) > 87384 OR p_sha256 IS DISTINCT FROM
        pg_catalog.encode(pg_catalog.sha256(pg_catalog.decode(p_data, 'base64')), 'hex') THEN
        RAISE EXCEPTION 'invalid_logo' USING ERRCODE = '22023';
    END IF;
    SELECT * INTO g FROM public.marketplace_logos WHERE listing_id = l.id AND status = 'pending' AND sha256 = p_sha256;
    IF FOUND THEN
        RETURN pg_catalog.jsonb_build_object('slug', l.slug, 'logo_id', g.id, 'status', 'pending');
    END IF;
    SELECT * INTO live FROM public.marketplace_versions WHERE id = l.live_version_id;
    SELECT * INTO g FROM public.marketplace_logos WHERE listing_id = l.id AND status = 'approved' AND sha256 = p_sha256;
    IF FOUND AND (live.id IS NULL OR g.subject = public.marketplace_logo_subject(live)) THEN
        RETURN pg_catalog.jsonb_build_object('error', 'logo_unchanged');
    END IF;
    IF (SELECT pg_catalog.count(*) FROM public.marketplace_logos WHERE created_by = p_user AND created_at > now() - interval '1 day')
        >= public.platform_limit_number('marketplaceLogosPerDay', 20) THEN
        RETURN pg_catalog.jsonb_build_object('error', 'logo_rate_limited');
    END IF;
    UPDATE public.marketplace_logos SET status = 'superseded', data = NULL, decided_at = now()
        WHERE listing_id = l.id AND status = 'pending';
    INSERT INTO public.marketplace_logos (listing_id, mime, data, sha256, mono, created_by)
        VALUES (l.id, p_mime, p_data, p_sha256, COALESCE(p_mono, false), p_user) RETURNING id INTO new_id;
    INSERT INTO public.platform_audit_log (actor, action, target_user, detail)
        VALUES (p_user, 'marketplace.logo_submit', p_user, pg_catalog.jsonb_build_object('slug', l.slug, 'logo', new_id, 'sha256', p_sha256));
    RETURN pg_catalog.jsonb_build_object('slug', l.slug, 'logo_id', new_id, 'status', 'pending');
END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_logo_submit(uuid, text, text, text, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.marketplace_logo_submit(uuid, text, text, text, text, boolean) TO service_role;

-- The approved logos of live listings the caller may see. `hosts` lets a client check that a connector it already has
-- is the one the picture was approved for.
CREATE FUNCTION public.marketplace_logos(p_slugs text[], p_agent text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    RETURN COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('slug', l.slug, 'mime', g.mime, 'data', g.data,
                   'mono', g.mono, 'hosts', g.subject->'hosts') ORDER BY l.slug)
        FROM public.marketplace_listings l
        JOIN public.marketplace_versions v ON v.id = l.live_version_id
        JOIN public.marketplace_logos g ON g.listing_id = l.id AND g.status = 'approved'
        WHERE l.slug = ANY (p_slugs[1:24]) AND l.status = 'live'
          AND g.subject = public.marketplace_logo_subject(v)
          AND NOT public.marketplace_restricted_hidden(l.publisher_id, v.allowed_agents, p_agent)), '[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_logos(text[], text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.marketplace_logos(text[], text) TO authenticated;

-- A publisher's own logos: what shows, what waits, and why the last one was refused.
CREATE FUNCTION public.marketplace_my_logos()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    RETURN COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('slug', l.slug,
                   'approved', public.marketplace_logo_json(a),
                   'rechecking', CASE WHEN a.id IS NOT NULL AND v.id IS NOT NULL AND a.subject <> public.marketplace_logo_subject(v) THEN true END,
                   'pending', public.marketplace_logo_json(p),
                   'refused', CASE WHEN p.id IS NULL AND last.status = 'rejected' THEN last.reason END)) ORDER BY l.slug)
        FROM (SELECT * FROM public.marketplace_listings
              WHERE publisher_id = auth.uid() AND kind = 'connector' ORDER BY updated_at DESC LIMIT 50) l
        LEFT JOIN public.marketplace_versions v ON v.id = l.live_version_id
        LEFT JOIN public.marketplace_logos a ON a.listing_id = l.id AND a.status = 'approved'
        LEFT JOIN public.marketplace_logos p ON p.listing_id = l.id AND p.status = 'pending'
        LEFT JOIN LATERAL (SELECT g.status, g.reason FROM public.marketplace_logos g WHERE g.listing_id = l.id
                           ORDER BY COALESCE(g.decided_at, g.created_at) DESC, g.created_at DESC LIMIT 1) last ON true
        WHERE a.id IS NOT NULL OR p.id IS NOT NULL OR last.status = 'rejected'), '[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_my_logos() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.marketplace_my_logos() TO authenticated;

-- A publisher takes their logo away at once; no review, since what is left is a plain icon. p_pending_only withdraws
-- just the one that waits.
CREATE FUNCTION public.marketplace_logo_remove(p_slug text, p_pending_only boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    l public.marketplace_listings%ROWTYPE;
    n int;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO l FROM public.marketplace_listings WHERE slug = p_slug AND publisher_id = auth.uid() FOR UPDATE;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'not_found');
    END IF;
    UPDATE public.marketplace_logos SET status = 'removed', data = NULL, decided_by = auth.uid(), decided_at = now()
        WHERE listing_id = l.id AND (status = 'pending' OR (status = 'approved' AND NOT COALESCE(p_pending_only, false)));
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n > 0 THEN
        INSERT INTO public.platform_audit_log (actor, action, target_user, detail)
            VALUES (auth.uid(), 'marketplace.logo_remove', auth.uid(), pg_catalog.jsonb_build_object('slug', l.slug));
    END IF;
    RETURN pg_catalog.jsonb_build_object('slug', l.slug, 'removed', n > 0);
END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_logo_remove(text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.marketplace_logo_remove(text, boolean) TO authenticated;

-- What reviewers have to look at: new logos, and approved ones whose listing now says or does something else.
CREATE FUNCTION public.marketplace_logos_pending()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    IF auth.uid() IS NULL OR NOT (public.is_platform_reader(auth.uid()) OR public.is_marketplace_reviewer(auth.uid())) THEN
        RAISE EXCEPTION 'Permission denied' USING ERRCODE = '42501';
    END IF;
    RETURN COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                   'slug', l.slug, 'publisher_email', u.email,
                   'logo', public.marketplace_logo_json(g),
                   'current', CASE WHEN g.status = 'pending' THEN public.marketplace_logo_json(a) END,
                   -- The listing changed under an approved logo.
                   'changed_from', CASE WHEN g.status = 'approved' THEN g.subject END,
                   'version_id', v.id, 'version', v.version, 'version_live', v.id = l.live_version_id,
                   'category', v.category, 'subject', s.subject,
                   'brand', public.marketplace_logo_brand(l.slug, s.subject),
                   'same_as', (SELECT o.slug FROM public.marketplace_logos og JOIN public.marketplace_listings o ON o.id = og.listing_id
                               WHERE og.sha256 = g.sha256 AND og.status = 'approved' AND o.publisher_id <> l.publisher_id
                               ORDER BY o.slug LIMIT 1))) ORDER BY g.created_at, g.id)
        FROM public.marketplace_logos g
        JOIN public.marketplace_listings l ON l.id = g.listing_id
        -- A listing that is live is judged by what people see now; a first one by what is waiting beside it.
        JOIN public.marketplace_versions v ON v.id = COALESCE(CASE WHEN l.status = 'live' THEN l.live_version_id END, l.pending_version_id)
        CROSS JOIN LATERAL (SELECT public.marketplace_logo_subject(v) AS subject) s
        LEFT JOIN public.marketplace_logos a ON a.listing_id = l.id AND a.status = 'approved'
        LEFT JOIN auth.users u ON u.id = l.publisher_id
        WHERE l.status <> 'suspended' AND (g.status = 'pending'
            OR (g.status = 'approved' AND l.status = 'live' AND g.subject <> s.subject
                AND NOT EXISTS (SELECT 1 FROM public.marketplace_logos w WHERE w.listing_id = l.id AND w.status = 'pending')))
        ), '[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_logos_pending() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.marketplace_logos_pending() TO authenticated;

-- Decides on one logo beside one version, so a name that changed after the reviewer looked is not approved with it.
-- Refusing an approved logo takes it down. A known name on somebody else's host needs p_confirm_brand.
CREATE FUNCTION public.marketplace_logo_review(p_logo_id uuid, p_version_id uuid, p_approve boolean, p_reason text DEFAULT NULL,
    p_confirm_brand boolean DEFAULT false)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    note text := NULLIF(pg_catalog.btrim(COALESCE(p_reason, '')), '');
    g public.marketplace_logos%ROWTYPE;
    l public.marketplace_listings%ROWTYPE;
    v public.marketplace_versions%ROWTYPE;
    listing uuid;
    said jsonb;
    known text;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_marketplace_reviewer(auth.uid()) THEN
        RAISE EXCEPTION 'Permission denied' USING ERRCODE = '42501';
    ELSIF p_approve IS NULL THEN
        RAISE EXCEPTION 'invalid_decision' USING ERRCODE = '22023';
    ELSIF NOT p_approve AND note IS NULL THEN
        RAISE EXCEPTION 'reason_required' USING ERRCODE = 'P0001';
    ELSIF pg_catalog.char_length(COALESCE(note, '')) > 500 THEN
        RAISE EXCEPTION 'reason_too_long' USING ERRCODE = 'P0001';
    END IF;
    -- The listing first, as everywhere else, so two decisions never wait for each other.
    SELECT listing_id INTO listing FROM public.marketplace_logos WHERE id = p_logo_id;
    SELECT * INTO l FROM public.marketplace_listings WHERE id = listing FOR UPDATE;
    SELECT * INTO g FROM public.marketplace_logos WHERE id = p_logo_id;
    IF g.id IS NULL OR g.status NOT IN ('pending', 'approved') OR l.status = 'suspended' THEN
        RAISE EXCEPTION 'logo_not_pending_review' USING ERRCODE = 'P0001';
    END IF;
    IF p_approve THEN
        SELECT * INTO v FROM public.marketplace_versions WHERE id = p_version_id AND listing_id = l.id
            AND id = COALESCE(CASE WHEN l.status = 'live' THEN l.live_version_id END, l.pending_version_id);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'listing_changed' USING ERRCODE = 'P0001';
        END IF;
        said := public.marketplace_logo_subject(v);
        known := public.marketplace_logo_brand(l.slug, said);
        IF known IS NOT NULL AND NOT COALESCE(p_confirm_brand, false) THEN
            RAISE EXCEPTION 'brand_confirmation_required' USING ERRCODE = 'P0001';
        END IF;
        UPDATE public.marketplace_logos SET status = 'superseded', data = NULL, decided_at = now()
            WHERE listing_id = l.id AND status = 'approved' AND id <> g.id;
    END IF;
    UPDATE public.marketplace_logos SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
            data = CASE WHEN p_approve THEN data END, subject = COALESCE(said, subject),
            decided_by = auth.uid(), decided_at = now(), reason = note
        WHERE id = g.id;
    INSERT INTO public.platform_audit_log (actor, action, target_user, detail)
        VALUES (auth.uid(), CASE WHEN p_approve THEN 'marketplace.logo_approve' ELSE 'marketplace.logo_reject' END, l.publisher_id,
                pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('slug', l.slug, 'logo', g.id, 'sha256', g.sha256,
                    'was', g.status, 'reason', note, 'brand_confirmed', known)));
    RETURN CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END;
END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_logo_review(uuid, uuid, boolean, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.marketplace_logo_review(uuid, uuid, boolean, text, boolean) TO authenticated;

COMMIT;
