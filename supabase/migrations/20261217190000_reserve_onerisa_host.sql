-- onerisa.<agents base domain> is the OncoEMR connector's host (risa-labs-inc/oncoemr-fhir-playground), never an agent's.
INSERT INTO public.agent_reserved_slugs (slug) VALUES ('onerisa') ON CONFLICT DO NOTHING;
