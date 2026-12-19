-- The main Grafana organization's login no longer reads the live account (data-boundaries phase 5; operator,
-- 2026-12-19). The private organization's login, grafana_schwab_ddowell, reads these tables (028), and no
-- dashboard of the main organization does any more.
-- A revoke on a hypertable covers its chunks. The sequences stay: they hold no account data.
-- 020's default privileges still give `grafana` SELECT on every later table in public: a migration that
-- creates another table of account data revokes it there.
REVOKE ALL ON public.account_snapshots, public.position_snapshots, public.order_status_history,
  public.account_message_rejects, public.orders, public.transactions FROM grafana;
