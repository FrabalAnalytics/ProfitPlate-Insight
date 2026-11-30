-- Finance imports POS sales through the existing reviewed workflow.
-- Menu/catalogue editing and stock reconciliation permissions stay separate.
begin;
create function private.pp_sales_write(org uuid) returns boolean language sql stable security definer set search_path='' as $$
 select private.pp_menu_write(org) or(
 not public.is_platform_admin() and exists(select 1 from public.organisations o
 join public.organisation_memberships m on m.organisation_id=o.id
 join public.membership_roles r on r.organisation_id=m.organisation_id and r.membership_id=m.id
 join auth.users u on u.id=m.user_id
 where o.id=org and o.access_state='ACTIVE' and m.user_id=auth.uid() and m.status='active'
 and u.email_confirmed_at is not null and r.role_code='finance' and r.location_id is null));
$$;
revoke all on function private.pp_sales_write(uuid) from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.cancel_sales_import(p_organisation_id uuid, p_batch_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$

begin

 if not private.pp_sales_write(p_organisation_id) then raise exception 'Sales access denied.' using errcode='42501'; end if;

 perform 1 from public.organisations where id=p_organisation_id for update;

 update public.sales_import_batches set state='CANCELLED' where organisation_id=p_organisation_id and id=p_batch_id and state in ('REVIEW','INVALID');

 if not found then raise exception 'Only an unposted import can be cancelled.' using errcode='22023'; end if;

 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'sales_import.cancelled',auth.uid(),p_batch_id,'{}');

end; $function$;

CREATE OR REPLACE FUNCTION public.post_sales_import_before_names(p_organisation_id uuid, p_batch_id uuid, p_controls jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$

declare batch public.sales_import_batches%rowtype; fresh_report jsonb; doc jsonb; row jsonb; p jsonb; header_id uuid; expected text; posted integer:=0;

begin

 if not private.pp_sales_write(p_organisation_id) then raise exception 'Sales import access denied.' using errcode='42501'; end if;

 perform 1 from public.organisations where id=p_organisation_id for update;

 select * into batch from public.sales_import_batches where organisation_id=p_organisation_id and id=p_batch_id for update;

 if not found then raise exception 'Import unavailable.' using errcode='42501'; end if;

 if batch.state='POSTED' then return jsonb_build_object('posted',true,'already_posted',true); end if;

 if batch.state='CANCELLED' then raise exception 'This import was cancelled.' using errcode='22023'; end if;

 fresh_report:=private.pp_validate_sales_csv(p_organisation_id,batch.source_csv,batch.source_organisation_code,batch.net_basis,batch.currency_code,batch.mappings);

 if fresh_report is distinct from batch.report then

  update public.sales_import_batches set report=fresh_report,state=case when (fresh_report->>'can_post')::boolean then 'REVIEW' else 'INVALID' end where id=batch.id;

  return jsonb_build_object('posted',false,'message','Review updated menu bindings, catalogue changes or duplicate findings before saving again.');

 end if;

 if not (fresh_report->>'can_post')::boolean then raise exception 'Fix all findings before recording sales.' using errcode='22023'; end if;

 if jsonb_typeof(p_controls) is distinct from 'object' or octet_length(p_controls::text)>32768 then raise exception 'Enter source receipt totals for reconciliation.' using errcode='22023'; end if;

 for doc in select value from jsonb_array_elements(fresh_report->'receipts') loop

  if not (doc->>'duplicate')::boolean then

   expected:=p_controls->>(doc->>'key');

   if expected is null or expected !~ '^(0|[1-9][0-9]{0,25})(\.[0-9]{1,12})?$' then raise exception 'Enter the customer total from receipt % (no commas).',doc->>'transaction_ref' using errcode='22023'; end if;

   if expected::numeric<>(doc->>'total')::numeric then raise exception 'Receipt total does not reconcile for %. Check all source lines and the selected tax format.',doc->>'transaction_ref' using errcode='22023'; end if;

  end if;

 end loop;

 for row in select value from jsonb_array_elements(fresh_report->'rows') loop

  if row->>'state'<>'READY' then continue; end if;

  p:=row->'prepared';

  select id into header_id from public.sales_headers where organisation_id=p_organisation_id and source_system=p->>'source_system' and location_id=(p->>'location_id')::uuid and transaction_ref=p->>'transaction_ref';

  if not found then

   select value into doc from jsonb_array_elements(fresh_report->'receipts') where value->>'key'=p->>'receipt_key';

   insert into public.sales_headers(organisation_id,source_system,location_id,transaction_ref,sale_date,channel_code,currency_code,source_status,net_basis,receipt_total,import_batch_id,created_by)

   values(p_organisation_id,p->>'source_system',(p->>'location_id')::uuid,p->>'transaction_ref',(p->>'sale_date')::date,p->>'channel_code',batch.currency_code,'PAID',batch.net_basis,(doc->>'total')::numeric,batch.id,auth.uid()) returning id into header_id;

  end if;

  insert into public.sales_lines(organisation_id,sale_id,line_ref,menu_item_id,menu_version_id,quantity,gross_sales,discount,tax,source_net_sales,net_revenue,customer_total,source_row,source_input,source_fingerprint,import_batch_id,created_by)

  values(p_organisation_id,header_id,p->>'line_ref',(p->>'menu_item_id')::uuid,(p->>'menu_version_id')::uuid,(p->>'quantity')::numeric,

   (p->>'gross_sales')::numeric,(p->>'discount')::numeric,(p->>'tax')::numeric,(p->>'source_net_sales')::numeric,(p->>'net_revenue')::numeric,

   (p->>'customer_total')::numeric,(row->>'row')::integer,row->'source',p->>'fingerprint',batch.id,auth.uid()); posted:=posted+1;

 end loop;

 update public.sales_import_batches set state='POSTED',controls=p_controls,posted_at=now(),posted_by=auth.uid() where id=batch.id;

 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'sales_import.posted',auth.uid(),batch.id,jsonb_build_object('new_lines',posted,'duplicates',fresh_report->'duplicates'));

 return jsonb_build_object('posted',true,'new_lines',posted,'duplicates',fresh_report->'duplicates');

end; $function$;

CREATE OR REPLACE FUNCTION public.sales_import_access(p_organisation_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$

 select jsonb_build_object('read',private.pp_sales_read(p_organisation_id),'write',private.pp_sales_write(p_organisation_id));

$function$;

CREATE OR REPLACE FUNCTION public.sales_menu_choices(p_organisation_id uuid, p_location_code text, p_day date, p_search text DEFAULT ''::text, p_page integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare site public.locations;result jsonb;begin

 if not private.pp_sales_write(p_organisation_id) then raise exception 'Sales import editing access required.' using errcode='42501';end if;

 if p_day is null or p_search is null or length(p_search)>80 or p_page is null or p_page not between 0 and 100000 then raise exception 'Choose a sales date and valid menu search.' using errcode='22023';end if;

 select * into site from public.locations where organisation_id=p_organisation_id and code=p_location_code;

 if not found then raise exception 'Map the POS outlet first, then choose its selling menu.' using errcode='22023';end if;

 with choices as(select m.id,m.code,v.name,v.version,r.name recipe_name,m.primary_category,m.subcategory,m.is_active,

  (select s.name from private.menu_stock_mappings x join public.stock_locations s on s.organisation_id=x.organisation_id and s.id=x.site_id where x.organisation_id=m.organisation_id and x.menu_id=m.id and x.outlet_id=site.id and x.effective_from<=p_day order by x.effective_from desc,x.version desc limit 1) centre

  from public.menu_items m join lateral(select * from public.menu_item_versions where organisation_id=m.organisation_id and menu_item_id=m.id and effective_from<=p_day order by effective_from desc,version desc limit 1)v on true join public.recipe_versions rv on rv.organisation_id=m.organisation_id and rv.id=v.recipe_version_id join public.recipes r on r.organisation_id=rv.organisation_id and r.id=rv.recipe_id

  where m.organisation_id=p_organisation_id and m.brand_id=site.brand_id and(m.location_id is null or m.location_id=site.id) and(p_search='' or v.name ilike '%'||p_search||'%' or m.code ilike '%'||p_search||'%')

  order by v.name,m.code limit 26 offset p_page*25)

 select jsonb_build_object('options',coalesce((select jsonb_agg(to_jsonb(q) order by name,code) from(select * from choices order by name,code limit 25)q),'[]'::jsonb),'more',(select count(*)>25 from choices)) into result;return result;

end $function$;

CREATE OR REPLACE FUNCTION public.sales_training_sample(p_organisation_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$declare day date;result jsonb;channel text;begin

 if not private.pp_sales_write(p_organisation_id) then raise exception 'Sales import editing access required.' using errcode='42501';end if;

 select(now() at time zone time_zone)::date into day from public.organisations where id=p_organisation_id;

 select code into channel from public.restaurant_sales_channels where organisation_id=p_organisation_id and is_active and code<>'STANDARD' order by name,code limit 1;

 if channel is null then raise exception 'Set up one active sales channel first, such as General sales. Standard selling price is a pricing rule, not a POS sales channel.' using errcode='22023';end if;

 select jsonb_build_object('date',day,'location',l.code,'location_name',l.name,'menu_name',v.name,'menu_code',m.code,'channel',channel) into result

 from public.locations l join public.menu_items m on m.organisation_id=l.organisation_id and m.brand_id=l.brand_id and(m.location_id is null or m.location_id=l.id)

 join lateral(select name from public.menu_item_versions where organisation_id=m.organisation_id and menu_item_id=m.id and effective_from<=day order by effective_from desc,version desc limit 1)v on true

 where l.organisation_id=p_organisation_id and l.is_active and m.is_active order by l.name,v.name,m.code limit 1;

 if result is null then raise exception 'Publish a final-recipe-linked selling menu at an active outlet before downloading its training sample.' using errcode='22023';end if;

 return result;

end $function$;

CREATE OR REPLACE FUNCTION public.stage_sales_import(p_organisation_id uuid, p_request_id uuid, p_filename text, p_csv text, p_source_org text, p_net_basis text, p_currency text, p_mappings jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$

declare batch uuid; previous public.sales_import_batches%rowtype; report jsonb; digest text;

begin

 if not private.pp_sales_write(p_organisation_id) then raise exception 'Sales import editing requires business-wide Finance or Restaurant Administrator access.' using errcode='42501'; end if;

 if p_request_id is null or p_filename is null or length(p_filename) not between 1 and 180 or p_csv is null or octet_length(p_csv)>131072

  or p_source_org is null or length(trim(p_source_org)) not between 1 and 40 or p_currency is null

  or p_net_basis is null or p_net_basis not in ('EXCLUSIVE','INCLUSIVE','GROSS_INCLUSIVE') then raise exception 'Check the file, source organisation, currency declaration and source tax format.' using errcode='22023'; end if;

 perform 1 from public.organisations where id=p_organisation_id for update;

 digest:=md5(jsonb_build_array(p_filename,p_csv,p_source_org,p_net_basis,p_currency,p_mappings)::text);

 select * into previous from public.sales_import_batches where organisation_id=p_organisation_id and request_id=p_request_id;

 if found then

  if previous.input_hash<>digest then raise exception 'This upload request was already used. Refresh before uploading different details.' using errcode='22023'; end if;

  return previous.id;

 end if;

 report:=private.pp_validate_sales_csv(p_organisation_id,p_csv,trim(p_source_org),p_net_basis,p_currency,p_mappings);

 insert into public.sales_import_batches(organisation_id,request_id,input_hash,source_hash,filename,source_csv,source_organisation_code,net_basis,currency_code,mappings,state,report,created_by)

 values(p_organisation_id,p_request_id,digest,encode(sha256(convert_to(p_csv,'UTF8')),'hex'),p_filename,p_csv,trim(p_source_org),p_net_basis,p_currency,p_mappings,

  case when (report->>'can_post')::boolean then 'REVIEW' else 'INVALID' end,report,auth.uid()) returning id into batch;

 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'sales_import.staged',auth.uid(),batch,jsonb_build_object('ready',report->'ready','rejected',report->'rejected'));

 return batch;

end; $function$;

notify pgrst,'reload schema';
commit;
