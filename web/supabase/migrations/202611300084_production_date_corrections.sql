-- Explicit Administrator corrections only. Applying this migration changes no batches.
begin;
create table private.production_date_corrections(
 organisation_id uuid not null references public.organisations(id),request_id uuid not null,
 actor_id uuid not null references auth.users(id),digest text not null,payload jsonb not null,
 created_at timestamptz not null default clock_timestamp(),primary key(organisation_id,request_id)
);
revoke all on private.production_date_corrections from public,anon,authenticated;
create trigger active_restaurant_write before insert or update or delete on private.production_date_corrections
 for each row execute function private.pp_require_active_restaurant();

create function public.production_date_records(p_organisation_id uuid,p_from date,p_to date) returns jsonb
language plpgsql stable security definer set search_path='' as $$begin
 if not private.pp_stock_read(p_organisation_id) or not private.pp_stock_role(p_organisation_id,'restaurant_admin',null) then
  raise exception 'Restaurant Administrator access is required.' using errcode='42501';end if;
 if p_from is null or p_to is null or p_to<p_from or p_to-p_from>93 then
  raise exception 'Choose up to 93 days of production records.' using errcode='22023';end if;
 return jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(q) order by q.document_date desc,q.reference) from
 (select d.id,d.reference,d.document_date,s.name centre,v.name recipe,i.name output_name,u.code unit,b.actual_output::text quantity,
 coalesce((select jsonb_agg(jsonb_build_object('old_date',x.value->>'old_date','new_date',c.payload->>'new_date','reason',c.payload->>'reason','at',c.created_at) order by c.created_at)
 from private.production_date_corrections c cross join lateral jsonb_array_elements(c.payload->'rows')x
 where c.organisation_id=d.organisation_id and x.value->>'id'=d.id::text),'[]'::jsonb) corrections
 from public.stock_documents d join public.processing_batches b on b.organisation_id=d.organisation_id and b.document_id=d.id
 join public.stock_locations s on s.organisation_id=d.organisation_id and s.id=d.source_id
 join public.recipe_versions v on v.organisation_id=d.organisation_id and v.id=d.recipe_version_id
 join public.items i on i.organisation_id=d.organisation_id and i.id=(d.output->>'item_id')::uuid
 join public.units_of_measure u on u.organisation_id=i.organisation_id and u.id=i.base_uom_id
 where d.organisation_id=p_organisation_id and d.kind='PRODUCTION' and d.state='POSTED' and d.document_date between p_from and p_to
 order by d.document_date desc,d.reference limit 100)q),'[]'::jsonb));
end $$;

create function public.correct_production_dates(p_organisation_id uuid,p_documents uuid[],p_date date,p_reason text,
 p_request_id uuid,p_evidence text default null,p_apply boolean default false) returns jsonb
language plpgsql security definer set search_path='' as $$
declare today date;ids uuid[];digest text;prior private.production_date_corrections;rows jsonb;movements jsonb;
 packet jsonb;evidence text;problem text;entry record;earliest date;sites uuid[];
begin
 if not private.pp_stock_role(p_organisation_id,'restaurant_admin',null) then
  raise exception 'Restaurant Administrator access is required to correct production dates.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id and access_state='ACTIVE' for update;
 if not found then raise exception 'An active restaurant is required.' using errcode='42501';end if;
 if p_request_id is null or p_apply is null or p_documents is null or cardinality(p_documents) not between 1 and 20
 or array_position(p_documents,null) is not null or length(trim(coalesce(p_reason,''))) not between 5 and 1000 then
  raise exception 'Select 1 to 20 batches and explain the date correction (5 to 1000 characters).' using errcode='22023';end if;
 select array_agg(distinct id order by id) into ids from unnest(p_documents)id;
 if cardinality(ids)<>cardinality(p_documents) then raise exception 'Select each batch once.' using errcode='22023';end if;
 digest:=md5(jsonb_build_array(ids,p_date,trim(p_reason))::text);
 select * into prior from private.production_date_corrections where organisation_id=p_organisation_id and request_id=p_request_id;
 if found then
  if prior.actor_id<>auth.uid() or prior.digest<>digest then raise exception 'Refresh before changing an applied correction.' using errcode='22023';end if;
  return prior.payload||jsonb_build_object('applied',true);
 end if;
 select(now() at time zone time_zone)::date into today from public.organisations where id=p_organisation_id;
 if p_date is null or p_date>today then raise exception 'Choose the actual production date, no later than today.' using errcode='22023';end if;
 perform 1 from public.stock_documents where organisation_id=p_organisation_id and id=any(ids) order by id for update;
 if (select count(*) from public.stock_documents d join public.processing_batches b on b.organisation_id=d.organisation_id and b.document_id=d.id
 where d.organisation_id=p_organisation_id and d.id=any(ids) and d.kind='PRODUCTION' and d.state='POSTED')<>cardinality(ids) then
  raise exception 'Select completed production batches from this restaurant.' using errcode='22023';end if;
 if exists(select 1 from public.stock_documents d join public.recipe_versions v on v.organisation_id=d.organisation_id and v.id=d.recipe_version_id
 where d.organisation_id=p_organisation_id and d.id=any(ids) and(d.document_date=p_date or v.effective_from>p_date)) then
  raise exception 'The corrected date must differ from the saved date and cannot precede the recipe effective date.' using errcode='22023';end if;
 select least(p_date,min(document_date)),array_agg(distinct source_id) into earliest,sites from public.stock_documents where organisation_id=p_organisation_id and id=any(ids);
 if exists(select 1 from private.weekly_counts where organisation_id=p_organisation_id and site_id=any(sites) and count_date>=earliest) or
 exists(select 1 from public.stock_documents where organisation_id=p_organisation_id and kind='COUNT' and state not in('CANCELLED','REJECTED') and source_id=any(sites) and document_date>=earliest) then
  raise exception 'A stock count exists on or after these dates. This correction requires count reconciliation; no dates or stock have changed.' using errcode='22023';end if;
 if exists(select 1 from private.monthly_close_reviews where organisation_id=p_organisation_id and(site_id is null or site_id=any(sites))
 and month>=date_trunc('month',earliest)::date and coalesce((payload->>'ready')::boolean,false)) then
  raise exception 'A completed monthly close covers these dates. Review the close before correcting historical production.' using errcode='22023';end if;
 select jsonb_agg(jsonb_build_object('id',d.id,'reference',d.reference,'old_date',d.document_date,'centre',s.name,'recipe',v.name,
 'output_name',i.name,'quantity',d.output->>'quantity','unit',u.code) order by d.id) into rows
 from public.stock_documents d join public.stock_locations s on s.organisation_id=d.organisation_id and s.id=d.source_id
 join public.recipe_versions v on v.organisation_id=d.organisation_id and v.id=d.recipe_version_id
 join public.items i on i.organisation_id=d.organisation_id and i.id=(d.output->>'item_id')::uuid
 join public.units_of_measure u on u.organisation_id=i.organisation_id and u.id=i.base_uom_id
 where d.organisation_id=p_organisation_id and d.id=any(ids);
 -- Collapse earlier correction pairs; the effective movements must still match this batch's evidence.
 select coalesce(jsonb_agg(to_jsonb(q) order by q.document_id,q.item_id,q.occurred_on),'[]'::jsonb) into movements from
 (select e.document_id,e.location_id,e.item_id,e.occurred_on,sum(e.quantity)::text quantity from public.stock_ledger e
 where e.organisation_id=p_organisation_id and e.document_id=any(ids) group by e.document_id,e.location_id,e.item_id,e.occurred_on having sum(e.quantity)<>0)q;
 if jsonb_array_length(movements)=0 or exists(select 1 from jsonb_array_elements(movements)m join public.stock_documents d on d.id=(m->>'document_id')::uuid
 where (m->>'occurred_on')::date<>d.document_date or (m->>'location_id')::uuid<>d.source_id) then
  raise exception 'Production ledger evidence differs. Ask support to review before changing its date.' using errcode='22023';end if;
 if exists(with expected as(
  select d.id document_id,(l->>'item_id')::uuid item_id,-(l->>'quantity')::numeric quantity
  from public.stock_documents d cross join lateral jsonb_array_elements(d.lines)l where d.organisation_id=p_organisation_id and d.id=any(ids)
  union all select d.id,(d.output->>'item_id')::uuid,(d.output->>'quantity')::numeric from public.stock_documents d where d.organisation_id=p_organisation_id and d.id=any(ids)),
  totals as(select document_id,item_id,sum(quantity)quantity from expected group by document_id,item_id),
  actual as(select (m->>'document_id')::uuid document_id,(m->>'item_id')::uuid item_id,sum((m->>'quantity')::numeric)quantity from jsonb_array_elements(movements)m group by 1,2)
  select 1 from totals e full join actual a using(document_id,item_id) where coalesce(e.quantity,0)<>coalesce(a.quantity,0)) then
  raise exception 'Production quantities do not match the stock ledger. Ask support to review this batch.' using errcode='22023';end if;
 -- Validate the full dated balance after moving all selected batches together, including dependent prepared stock.
 with affected as(select distinct (m->>'location_id')::uuid site,(m->>'item_id')::uuid item from jsonb_array_elements(movements)m),
 changes as(select e.location_id site,e.item_id item,e.occurred_on movement_day,e.quantity qty from public.stock_ledger e
 join affected a on a.site=e.location_id and a.item=e.item_id where e.organisation_id=p_organisation_id
 union all select (m->>'location_id')::uuid,(m->>'item_id')::uuid,(m->>'occurred_on')::date,-(m->>'quantity')::numeric from jsonb_array_elements(movements)m
 union all select (m->>'location_id')::uuid,(m->>'item_id')::uuid,p_date,(m->>'quantity')::numeric from jsonb_array_elements(movements)m),
 daily as(select site,item,movement_day,sum(qty)qty from changes group by site,item,movement_day),
 running as(select site,item,movement_day,sum(qty)over(partition by site,item order by movement_day)balance from daily)
 select i.name||' on '||r.movement_day::text into problem from running r join public.items i on i.organisation_id=p_organisation_id and i.id=r.item
 where r.balance<0 order by r.movement_day,i.name limit 1;
 if problem is not null then raise exception 'The correction would leave insufficient dated stock for %. Include dependent batches or review earlier receipts.',problem using errcode='22023';end if;
 evidence:=md5(jsonb_build_array(digest,rows,movements,(select coalesce(max(id),0) from public.stock_ledger where organisation_id=p_organisation_id and location_id=any(sites)))::text);
 packet:=jsonb_build_object('rows',rows,'new_date',p_date,'reason',trim(p_reason),'evidence',evidence,'applied',false);
 if not p_apply then return packet;end if;
 if p_evidence is distinct from evidence then raise exception 'Stock records changed. Review the date correction again before applying.' using errcode='22023';end if;
 -- Append cancelling and replacement entries: never delete or rewrite original stock ledger rows.
 for entry in select value from jsonb_array_elements(movements) loop
  insert into public.stock_ledger(organisation_id,document_id,location_id,item_id,quantity,occurred_on)
  values(p_organisation_id,(entry.value->>'document_id')::uuid,(entry.value->>'location_id')::uuid,(entry.value->>'item_id')::uuid,-(entry.value->>'quantity')::numeric,(entry.value->>'occurred_on')::date),
  (p_organisation_id,(entry.value->>'document_id')::uuid,(entry.value->>'location_id')::uuid,(entry.value->>'item_id')::uuid,(entry.value->>'quantity')::numeric,p_date);
 end loop;
 update public.stock_documents set document_date=p_date where organisation_id=p_organisation_id and id=any(ids);
 packet:=packet||jsonb_build_object('applied',true);
 insert into private.production_date_corrections values(p_organisation_id,p_request_id,auth.uid(),digest,packet,clock_timestamp());
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details)
 values(p_organisation_id,'PRODUCTION_DATES_CORRECTED',auth.uid(),p_request_id,packet||jsonb_build_object('current_balance_changed',false,'cost_snapshots_preserved',true));
 return packet;
end $$;
revoke all on function public.production_date_records(uuid,date,date),public.correct_production_dates(uuid,uuid[],date,text,uuid,text,boolean) from public,anon;
grant execute on function public.production_date_records(uuid,date,date),public.correct_production_dates(uuid,uuid[],date,text,uuid,text,boolean) to authenticated;
notify pgrst,'reload schema';
commit;
