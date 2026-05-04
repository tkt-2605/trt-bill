SET session_replication_role = replica;

--
-- PostgreSQL database dump
--

-- \restrict 4zS2e01nb7kgOeprDKzlV2JdAX1058gfuE2xxJUX1QkSvbrw1lyomKWX5SSy1YH

-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.6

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
-- Data for Name: audit_log_entries; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: custom_oauth_providers; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: flow_state; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: users; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--

INSERT INTO "auth"."users" ("instance_id", "id", "aud", "role", "email", "encrypted_password", "email_confirmed_at", "invited_at", "confirmation_token", "confirmation_sent_at", "recovery_token", "recovery_sent_at", "email_change_token_new", "email_change", "email_change_sent_at", "last_sign_in_at", "raw_app_meta_data", "raw_user_meta_data", "is_super_admin", "created_at", "updated_at", "phone", "phone_confirmed_at", "phone_change", "phone_change_token", "phone_change_sent_at", "email_change_token_current", "email_change_confirm_status", "banned_until", "reauthentication_token", "reauthentication_sent_at", "is_sso_user", "deleted_at", "is_anonymous") VALUES
	('00000000-0000-0000-0000-000000000000', 'd0f49306-181a-463b-935d-aef8603f8b53', 'authenticated', 'authenticated', 'admin@staff.trt.internal', '', '2026-05-02 21:19:09.965546+00', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '{"provider": "custom", "providers": ["custom"]}', '{"username": "admin"}', NULL, '2026-05-02 21:19:09.965546+00', '2026-05-02 21:19:09.965546+00', NULL, NULL, '', '', NULL, '', 0, NULL, '', NULL, false, NULL, false),
	('00000000-0000-0000-0000-000000000000', '58991916-7bba-4212-a9fe-046f35ee6b80', 'authenticated', 'authenticated', 'tkt@staff.trt.internal', '', '2026-05-03 16:35:08.473449+00', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '{"provider": "custom", "providers": ["custom"]}', '{"username": "tkt"}', NULL, '2026-05-03 16:35:08.473449+00', '2026-05-03 16:35:08.473449+00', NULL, NULL, '', '', NULL, '', 0, NULL, '', NULL, false, NULL, false),
	('00000000-0000-0000-0000-000000000000', '7456fa49-d79b-444f-8d5e-96868fdc52af', 'authenticated', 'authenticated', 'thiru@staff.trt.internal', '', '2026-05-03 16:46:23.548569+00', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '{"provider": "custom", "providers": ["custom"]}', '{"username": "thiru"}', NULL, '2026-05-03 16:46:23.548569+00', '2026-05-03 16:46:23.548569+00', NULL, NULL, '', '', NULL, '', 0, NULL, '', NULL, false, NULL, false);


--
-- Data for Name: identities; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: instances; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: oauth_clients; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: sessions; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: mfa_amr_claims; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: mfa_factors; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: mfa_challenges; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: oauth_authorizations; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: oauth_client_states; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: oauth_consents; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: one_time_tokens; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: refresh_tokens; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: sso_providers; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: saml_providers; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: saml_relay_states; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: sso_domains; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: webauthn_challenges; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: webauthn_credentials; Type: TABLE DATA; Schema: auth; Owner: supabase_auth_admin
--



--
-- Data for Name: profiles; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO "public"."profiles" ("id", "username", "full_name", "role", "is_active", "password_hash", "created_at", "updated_at") VALUES
	('d0f49306-181a-463b-935d-aef8603f8b53', 'admin', 'Administrator', 'admin', true, '$2a$10$aDooZO0bJXCMwikrxX9Uh.xuXS8Aj4sDfxHR6KMbnJj4YWslJwj0y', '2026-05-02 21:19:09.965546+00', '2026-05-02 21:19:09.965546+00'),
	('58991916-7bba-4212-a9fe-046f35ee6b80', 'tkt', 'tkt', 'cashier', true, '$2a$10$GrpkZK6Sm0oHIxt/u9q5ou3KymUTgTuOztsMXS.ex2hsIiQZ9A78O', '2026-05-03 16:35:08.473449+00', '2026-05-03 16:35:08.473449+00'),
	('7456fa49-d79b-444f-8d5e-96868fdc52af', 'thiru', 'thiru', 'stock_manager', true, '$2a$10$vPrS/p.aCjcgsJF0Gw467OUuc3ibR5TdGQLy5SvPmGHBbWyl38p5u', '2026-05-03 16:46:23.548569+00', '2026-05-03 16:46:23.548569+00');


--
-- Data for Name: activity_log; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: audit_log; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO "public"."audit_log" ("id", "table_name", "record_id", "action", "old_data", "new_data", "changed_by", "changed_at") VALUES
	(1, 'customers', '1', 'INSERT', NULL, '{"id": 1, "name": "Walk-in Customer", "email": null, "phone": "0000000000", "address": null, "balance": 0.00, "is_active": true, "created_at": "2026-05-02T21:03:32.237171+00:00", "deleted_at": null, "updated_at": "2026-05-02T21:03:32.237171+00:00", "updated_by": null, "credit_limit": 0.00, "loyalty_points": 0.00, "can_order_online": false, "portal_last_login": null, "credit_enforcement": "hard", "portal_password_hash": null, "loyalty_points_expiry": null}', NULL, '2026-05-02 21:03:32.237171+00');


--
-- Data for Name: customers; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO "public"."customers" ("id", "name", "phone", "email", "credit_limit", "balance", "credit_enforcement", "loyalty_points", "loyalty_points_expiry", "can_order_online", "portal_password_hash", "portal_last_login", "is_active", "deleted_at", "created_at", "updated_at", "updated_by", "address") VALUES
	(1, 'Walk-in Customer', '0000000000', NULL, 0.00, 0.00, 'hard', 0.00, NULL, false, NULL, NULL, true, NULL, '2026-05-02 21:03:32.237171+00', '2026-05-02 21:03:32.237171+00', NULL, NULL);


--
-- Data for Name: bills; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: categories; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: products; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO "public"."products" ("id", "name", "brand", "category_id", "base_unit", "base_price", "cost_price", "barcode", "discount_ineligible", "is_active", "created_at", "updated_at", "updated_by", "hsn_code", "return_ineligible", "is_stock_tracked", "tax_rate") VALUES
	(2, 'book', NULL, NULL, 'piece', 50.00, 50.00, NULL, false, true, '2026-05-03 15:14:23.640593+00', '2026-05-03 15:14:23.640593+00', 'd0f49306-181a-463b-935d-aef8603f8b53', NULL, false, true, NULL),
	(1, 'Loose item wrapper', 'NULL', NULL, 'piece', 0.00, NULL, 'LOOSE-ITEM-SYS', true, true, '2026-05-02 21:03:32.237171+00', '2026-05-02 21:03:32.237171+00', NULL, NULL, true, false, NULL);


--
-- Data for Name: product_price_tiers; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: bill_items; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: bill_returns; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: bill_return_items; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: cash_sessions; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: cash_movements; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: credit_ledger; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: customer_addresses; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: login_attempts; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO "public"."login_attempts" ("id", "username", "attempted_at", "succeeded") VALUES
	(1, 'admin', '2026-05-02 21:16:02.650523+00', false),
	(2, 'admin', '2026-05-02 21:16:09.918012+00', false),
	(3, 'admin', '2026-05-02 21:16:14.877719+00', false),
	(4, 'admin', '2026-05-02 21:16:19.898922+00', false),
	(5, 'admin', '2026-05-02 21:16:24.33017+00', false),
	(6, 'admin', '2026-05-02 21:19:30.808284+00', true),
	(39, 'admin', '2026-05-03 15:09:04.410237+00', true),
	(40, 'admin', '2026-05-03 15:54:07.586931+00', true),
	(41, 'admin', '2026-05-03 16:30:32.663454+00', true),
	(42, 'tkt', '2026-05-03 16:37:12.820711+00', true),
	(43, 'admin', '2026-05-03 16:37:24.78561+00', true),
	(44, 'tkt', '2026-05-03 16:37:41.188297+00', true),
	(45, 'tkt', '2026-05-03 16:43:05.330636+00', true),
	(46, 'admin', '2026-05-03 16:45:55.374251+00', true),
	(47, 'thiru', '2026-05-03 16:46:31.120117+00', true),
	(48, 'admin', '2026-05-03 16:47:01.058946+00', true);


--
-- Data for Name: loyalty_ledger; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: online_orders; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: online_order_events; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: online_order_items; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: payment_gateway_txns; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: payments; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: promo_settings; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO "public"."promo_settings" ("id", "is_active", "threshold_amount", "points_earn_rate", "discount_percent", "points_expiry_days", "updated_at", "updated_by", "thermal_printer_name", "loose_product_id") VALUES
	(1, true, 5000.00, 1.00, 5.00, 90, '2026-05-02 21:03:32.237171+00', NULL, NULL, NULL);


--
-- Data for Name: suppliers; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: purchase_orders; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: purchase_order_items; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: quotations; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: quotation_items; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: stock_movements; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: stock_reorder_levels; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: store_registers; Type: TABLE DATA; Schema: public; Owner: postgres
--

INSERT INTO "public"."store_registers" ("id", "register_name", "is_active", "created_at") VALUES
	('8a655229-838a-4896-9ba6-5f2025edcd0d', 'COUNTER 1', true, '2026-05-03 15:53:53.283078+00');


--
-- Data for Name: supplier_ledger; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: supplier_products; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: unit_conversions; Type: TABLE DATA; Schema: public; Owner: postgres
--



--
-- Data for Name: buckets; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: buckets_analytics; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: buckets_vectors; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: iceberg_namespaces; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: iceberg_tables; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: objects; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: s3_multipart_uploads; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: s3_multipart_uploads_parts; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: vector_indexes; Type: TABLE DATA; Schema: storage; Owner: supabase_storage_admin
--



--
-- Data for Name: hooks; Type: TABLE DATA; Schema: supabase_functions; Owner: supabase_functions_admin
--



--
-- Name: refresh_tokens_id_seq; Type: SEQUENCE SET; Schema: auth; Owner: supabase_auth_admin
--

SELECT pg_catalog.setval('"auth"."refresh_tokens_id_seq"', 1, false);


--
-- Name: activity_log_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."activity_log_id_seq"', 1, false);


--
-- Name: audit_log_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."audit_log_id_seq"', 1, true);


--
-- Name: bill_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."bill_items_id_seq"', 1, false);


--
-- Name: bill_return_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."bill_return_items_id_seq"', 1, false);


--
-- Name: bill_returns_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."bill_returns_id_seq"', 1, false);


--
-- Name: bill_serial_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."bill_serial_seq"', 1, false);


--
-- Name: bills_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."bills_id_seq"', 1, false);


--
-- Name: cash_movements_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."cash_movements_id_seq"', 1, false);


--
-- Name: cash_sessions_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."cash_sessions_id_seq"', 1, false);


--
-- Name: categories_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."categories_id_seq"', 1, false);


--
-- Name: credit_ledger_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."credit_ledger_id_seq"', 1, false);


--
-- Name: customer_addresses_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."customer_addresses_id_seq"', 1, false);


--
-- Name: customers_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."customers_id_seq"', 1, false);


--
-- Name: login_attempts_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."login_attempts_id_seq"', 78, true);


--
-- Name: loyalty_ledger_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."loyalty_ledger_id_seq"', 1, false);


--
-- Name: online_order_events_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."online_order_events_id_seq"', 1, false);


--
-- Name: online_order_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."online_order_items_id_seq"', 1, false);


--
-- Name: online_orders_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."online_orders_id_seq"', 1, false);


--
-- Name: payment_gateway_txns_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."payment_gateway_txns_id_seq"', 1, false);


--
-- Name: payments_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."payments_id_seq"', 1, false);


--
-- Name: product_price_tiers_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."product_price_tiers_id_seq"', 1, false);


--
-- Name: products_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."products_id_seq"', 1, true);


--
-- Name: purchase_order_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."purchase_order_items_id_seq"', 1, false);


--
-- Name: purchase_orders_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."purchase_orders_id_seq"', 1, false);


--
-- Name: quotation_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."quotation_items_id_seq"', 1, false);


--
-- Name: quotations_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."quotations_id_seq"', 1, false);


--
-- Name: stock_movements_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."stock_movements_id_seq"', 1, false);


--
-- Name: supplier_ledger_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."supplier_ledger_id_seq"', 1, false);


--
-- Name: supplier_products_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."supplier_products_id_seq"', 1, false);


--
-- Name: suppliers_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."suppliers_id_seq"', 1, false);


--
-- Name: unit_conversions_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('"public"."unit_conversions_id_seq"', 1, false);


--
-- Name: hooks_id_seq; Type: SEQUENCE SET; Schema: supabase_functions; Owner: supabase_functions_admin
--

SELECT pg_catalog.setval('"supabase_functions"."hooks_id_seq"', 1, false);


--
-- PostgreSQL database dump complete
--

-- \unrestrict 4zS2e01nb7kgOeprDKzlV2JdAX1058gfuE2xxJUX1QkSvbrw1lyomKWX5SSy1YH

RESET ALL;
