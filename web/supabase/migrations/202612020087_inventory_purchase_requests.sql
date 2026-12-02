-- Inventory-to-Procurement purchasing requests. No stock posting or PO approval is added.
begin;
create table private.purchase_requests(
 id uuid primary key default gen_random_uuid(),organisation_id uuid not null references public.organisations(id),submission_id uuid not null,input_hash text not null,
 reference text not null,site_id uuid not null,location_id uuid not null,submitted_on date not null,needed_by date,priority text not null check(priority in('NORMAL','URGENT')),
 note text not null,created_by uuid not null references auth.users(id),created_label text not null,created_at timestamptz not null default clock_timestamp(),
 state text not null default 'SUBMITTED' check(state in('SUBMITTED','REVIEWED','IN_PROGRESS','PART_ORDERED','ORDERED','DECLINED','CANCELLED')),
 revision integer not null default 1,updated_at timestamptz not null default clock_timestamp(),
 unique(organisation_id,id),unique(organisation_id,reference),unique(organisation_id,submission_id),
 foreign key(organisation_id,site_id) references public.stock_locations(organisation_id,id),foreign key(organisation_id,location_id) references public.locations(organisation_id,id)
);
create table private.purchase_request_lines(
 id uuid primary key default gen_random_uuid(),organisation_id uuid not null,request_id uuid not null,position integer not null,item_id uuid not null,
 item_name text not null,item_code text not null,uom_id uuid not null,unit_code text not null,quantity numeric(38,12) not null check(quantity>0),on_hand numeric(38,12) not null,note text not null,
 unique(organisation_id,id),unique(organisation_id,request_id,id),unique(organisation_id,request_id,item_id),
 foreign key(organisation_id,request_id) references private.purchase_requests(organisation_id,id),foreign key(organisation_id,item_id) references public.items(organisation_id,id)
);
create table private.purchase_request_events(
 id bigint generated always as identity primary key,organisation_id uuid not null,request_id uuid not null,event_type text not null,
 actor_id uuid not null references auth.users(id),actor_label text not null,note text not null default '',details jsonb not null default '{}',created_at timestamptz not null default clock_timestamp(),
 foreign key(organisation_id,request_id) references private.purchase_requests(organisation_id,id)
);
create unique index purchase_request_seen_once on private.purchase_request_events(organisation_id,request_id,actor_id) where event_type='SEEN';
create table private.purchase_request_views(
 organisation_id uuid not null,request_id uuid not null,user_id uuid not null references auth.users(id),last_event_id bigint not null,viewed_at timestamptz not null default clock_timestamp(),
 primary key(organisation_id,request_id,user_id),foreign key(organisation_id,request_id) references private.purchase_requests(organisation_id,id)
);
create table private.purchase_request_orders(
 id uuid primary key default gen_random_uuid(),organisation_id uuid not null,request_id uuid not null,request_line_id uuid not null,order_id uuid not null,order_line_id uuid not null,
 quantity numeric(38,12) not null check(quantity>0),order_revision integer not null,linked_by uuid not null references auth.users(id),created_at timestamptz not null default clock_timestamp(),
 is_active boolean not null default true,unlinked_by uuid references auth.users(id),unlinked_at timestamptz,
 foreign key(organisation_id,request_id,request_line_id) references private.purchase_request_lines(organisation_id,request_id,id),
 foreign key(organisation_id,order_id,order_line_id) references public.purchase_order_lines(organisation_id,order_id,id)
);
create unique index purchase_request_allocation_once on private.purchase_request_orders(organisation_id,request_line_id,order_line_id) where is_active;
create table private.purchase_request_commands(organisation_id uuid not null,command_id uuid not null,actor_id uuid not null references auth.users(id),digest text not null,result jsonb not null,primary key(organisation_id,command_id));
create index purchase_request_inbox on private.purchase_requests(organisation_id,state,location_id,created_at desc);
create index purchase_request_history on private.purchase_request_events(organisation_id,request_id,id);
create index purchase_request_po_allocations on private.purchase_request_orders(organisation_id,order_line_id) where is_active;
do $$declare t text;begin foreach t in array array['purchase_requests','purchase_request_lines','purchase_request_events','purchase_request_views','purchase_request_orders','purchase_request_commands'] loop
 execute format('alter table private.%I enable row level security',t);execute format('revoke all on private.%I from public,anon,authenticated',t);
 execute format('create trigger active_restaurant_write before insert or update or delete on private.%I for each row execute function private.pp_require_active_restaurant()',t);
 end loop;end $$;
create trigger immutable_request_events before update or delete on private.purchase_request_events for each row execute function private.pp_procurement_immutable();

create function private.pp_pr_active(org uuid) returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.organisations o join public.organisation_memberships m on m.organisation_id=o.id where o.id=org and o.access_state='ACTIVE' and m.user_id=auth.uid() and m.status='active');
$$;
create function private.pp_pr_role(org uuid,role_name text,outlet uuid) returns boolean language sql stable security definer set search_path='' as $$select private.pp_pr_active(org) and private.pp_stock_role(org,role_name,outlet);$$;
create function private.pp_pr_process(org uuid,outlet uuid) returns boolean language sql stable security definer set search_path='' as $$select private.pp_pr_role(org,'restaurant_admin',null) or private.pp_pr_role(org,'procurement',outlet);$$;
create function private.pp_pr_send(org uuid,site uuid,outlet uuid) returns boolean language sql stable security definer set search_path='' as $$
 select (private.pp_pr_role(org,'restaurant_admin',null) or (private.pp_pr_role(org,'inventory_manager',outlet) and exists(select 1 from public.stock_locations s join public.organisation_memberships m on m.organisation_id=s.organisation_id and m.id=s.responsible_membership_id where s.organisation_id=org and s.id=site and m.user_id=auth.uid() and m.status='active'))) and private.pp_stock_site(org,site,'request')
 and exists(select 1 from public.stock_locations where organisation_id=org and id=site and(outlet_id is null or outlet_id=outlet));
$$;
create function private.pp_pr_read(org uuid,request uuid) returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from private.purchase_requests r where r.organisation_id=org and r.id=request and(private.pp_pr_process(org,r.location_id) or(private.pp_pr_role(org,'inventory_manager',r.location_id) and private.pp_stock_site(org,r.site_id,'read') and exists(select 1 from public.stock_locations s join public.organisation_memberships m on m.organisation_id=s.organisation_id and m.id=s.responsible_membership_id where s.organisation_id=org and s.id=r.site_id and m.user_id=auth.uid() and m.status='active'))
 or private.pp_pr_role(org,'ceo',r.location_id) or private.pp_pr_role(org,'finance',r.location_id) or private.pp_pr_role(org,'operations',r.location_id)));
$$;
create function private.pp_pr_label(org uuid) returns text language sql stable security definer set search_path='' as $$
 select coalesce(nullif(trim(m.display_name),''),u.email,auth.uid()::text) from public.organisation_memberships m join auth.users u on u.id=m.user_id where m.organisation_id=org and m.user_id=auth.uid() and m.status='active';
$$;
create function private.pp_pr_updates(org uuid,request uuid) returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from private.purchase_request_events e join private.purchase_requests r on r.organisation_id=e.organisation_id and r.id=e.request_id
 where e.organisation_id=org and e.request_id=request and e.actor_id<>auth.uid() and e.event_type not in('SUBMITTED','SEEN') and private.pp_pr_send(org,r.site_id,r.location_id)
 and e.id>coalesce((select last_event_id from private.purchase_request_views where organisation_id=org and request_id=request and user_id=auth.uid()),0));
$$;
create function private.pp_pr_event(org uuid,request uuid,kind text,note text default '',details jsonb default '{}') returns void language sql security definer set search_path='' as $$
 insert into private.purchase_request_events(organisation_id,request_id,event_type,actor_id,actor_label,note,details) values(org,request,kind,auth.uid(),private.pp_pr_label(org),note,details||jsonb_build_object('acting_role',case when private.pp_pr_role(org,'procurement',(select location_id from private.purchase_requests where organisation_id=org and id=request)) then 'Procurement' when private.pp_pr_role(org,'restaurant_admin',null) then 'Restaurant Administrator' else 'Inventory Manager' end));
$$;
create function private.pp_pr_ordered(org uuid,line uuid) returns numeric language sql stable security definer set search_path='' as $$select coalesce(sum(quantity),0) from private.purchase_request_orders where organisation_id=org and request_line_id=line and is_active;$$;
create function private.pp_pr_restate(org uuid,request uuid) returns void language sql security definer set search_path='' as $$
 update private.purchase_requests set state=case when not exists(select 1 from private.purchase_request_lines l where l.organisation_id=org and l.request_id=request and private.pp_pr_ordered(org,l.id)<l.quantity) then 'ORDERED'
 when exists(select 1 from private.purchase_request_orders where organisation_id=org and request_id=request and is_active) then 'PART_ORDERED' else 'IN_PROGRESS' end,revision=revision+1,updated_at=clock_timestamp() where organisation_id=org and id=request;
$$;

create function public.purchase_request_options(p_organisation_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$declare sites jsonb;outlets jsonb;items jsonb;allowed boolean;begin
 allowed:=private.pp_pr_active(p_organisation_id) and exists(select 1 from public.organisation_memberships m join public.membership_roles r on r.organisation_id=m.organisation_id and r.membership_id=m.id where m.organisation_id=p_organisation_id and m.user_id=auth.uid() and m.status='active' and r.role_code in('restaurant_admin','inventory_manager','procurement','ceo','finance','operations'));
 if not allowed then raise exception 'Purchase request access is required.' using errcode='42501';end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',l.id,'name',l.name) order by l.name),'[]'::jsonb) into outlets from public.locations l where l.organisation_id=p_organisation_id and l.is_active and(private.pp_pr_role(p_organisation_id,'inventory_manager',l.id) or private.pp_pr_role(p_organisation_id,'restaurant_admin',null));
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'outlet_id',s.outlet_id) order by s.name),'[]'::jsonb) into sites from public.stock_locations s where s.organisation_id=p_organisation_id and s.is_active and exists(select 1 from jsonb_array_elements(outlets)l where private.pp_pr_send(p_organisation_id,s.id,(l->>'id')::uuid));
 select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'name',i.name,'code',i.code,'unit',u.code,'item_type',i.item_type,'centre_ids',a.ids,'balances',a.balances) order by i.name),'[]'::jsonb) into items from public.items i join public.units_of_measure u on u.organisation_id=i.organisation_id and u.id=i.base_uom_id
 cross join lateral(select coalesce(jsonb_agg(s->'id'),'[]'::jsonb) ids,coalesce(jsonb_agg(jsonb_build_object('site_id',s->'id','quantity',private.pp_stock_balance(p_organisation_id,(s->>'id')::uuid,i.id)::text)),'[]'::jsonb) balances from jsonb_array_elements(sites)s where private.pp_centre_material(p_organisation_id,(s->>'id')::uuid,i.id))a
 where i.organisation_id=p_organisation_id and i.is_active and i.stock_tracked and jsonb_array_length(a.ids)>0;
 return jsonb_build_object('send',jsonb_array_length(sites)>0,'sites',sites,'outlets',outlets,'items',items);
end $$;

create function public.submit_purchase_request(p_organisation_id uuid,p_submission_id uuid,p_document jsonb,p_lines jsonb) returns uuid language plpgsql security definer set search_path='' as $$
declare request uuid:=gen_random_uuid();prior private.purchase_requests;digest text:=md5(jsonb_build_array(p_document,p_lines)::text);site uuid;outlet uuid;due date;today date;item public.items;entry jsonb;seen uuid[]:='{}';qty numeric;n integer:=0;unit text;begin
 if not private.pp_pr_active(p_organisation_id) then raise exception 'Active restaurant membership is required.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 if p_submission_id is null or jsonb_typeof(p_document) is distinct from 'object' or jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 50 or octet_length(p_document::text)>8192 or octet_length(p_lines::text)>65536 then raise exception 'Enter up to 50 materials and their required quantities.' using errcode='22023';end if;
 begin site:=(p_document->>'site_id')::uuid;outlet:=(p_document->>'location_id')::uuid;due:=nullif(p_document->>'needed_by','')::date;exception when others then raise exception 'Choose the requesting centre, purchasing outlet and required date.' using errcode='22023';end;
 if not private.pp_pr_send(p_organisation_id,site,outlet) then raise exception 'Inventory Manager access is required for this centre and outlet.' using errcode='42501';end if;
 select * into prior from private.purchase_requests where organisation_id=p_organisation_id and submission_id=p_submission_id;
 if found then if prior.created_by<>auth.uid() or prior.input_hash<>digest then raise exception 'This submission was already used. Refresh before changing a submitted request.' using errcode='22023';end if;return prior.id;end if;
 select(now() at time zone time_zone)::date into today from public.organisations where id=p_organisation_id;
 if not exists(select 1 from public.stock_locations where organisation_id=p_organisation_id and id=site and is_active) or not exists(select 1 from public.locations where organisation_id=p_organisation_id and id=outlet and is_active) or(due is not null and due<today)
 or coalesce(p_document->>'priority','NORMAL') not in('NORMAL','URGENT') or length(trim(coalesce(p_document->>'note',''))) not between 5 and 1000 then raise exception 'Choose active locations, a required date from today onward, and explain the purchase need (5 to 1000 characters).' using errcode='22023';end if;
 insert into private.purchase_requests(id,organisation_id,submission_id,input_hash,reference,site_id,location_id,submitted_on,needed_by,priority,note,created_by,created_label)
 values(request,p_organisation_id,p_submission_id,digest,'PRQ-'||upper(substr(replace(request::text,'-',''),1,12)),site,outlet,today,due,coalesce(p_document->>'priority','NORMAL'),trim(p_document->>'note'),auth.uid(),private.pp_pr_label(p_organisation_id));
 for entry in select value from jsonb_array_elements(p_lines) loop
  select * into item from public.items where organisation_id=p_organisation_id and id=(entry->>'item_id')::uuid and is_active and stock_tracked;
  if item.id is null or item.id=any(seen) or not private.pp_centre_material(p_organisation_id,site,item.id) or length(coalesce(entry->>'note',''))>500 then raise exception 'Choose distinct materials assigned to this centre and keep each material note within 500 characters.' using errcode='22023';end if;
  qty:=private.pp_stock_number(entry->>'quantity',false);select code into unit from public.units_of_measure where organisation_id=p_organisation_id and id=item.base_uom_id;
  if unit is null then raise exception 'Complete the material base unit first.' using errcode='22023';end if;
  n:=n+1;insert into private.purchase_request_lines(organisation_id,request_id,position,item_id,item_name,item_code,uom_id,unit_code,quantity,on_hand,note)
  values(p_organisation_id,request,n,item.id,item.name,item.code,item.base_uom_id,unit,qty,private.pp_stock_balance(p_organisation_id,site,item.id),trim(coalesce(entry->>'note','')));seen:=array_append(seen,item.id);
 end loop;
 perform private.pp_pr_event(p_organisation_id,request,'SUBMITTED',trim(p_document->>'note'),jsonb_build_object('materials',n));
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'PURCHASE_REQUEST_SUBMITTED',auth.uid(),request,jsonb_build_object('centre',site,'outlet',outlet,'materials',n,'stock_changed',false));return request;
end $$;

create function public.get_purchase_request(p_organisation_id uuid,p_request_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$declare r private.purchase_requests;begin
 if not private.pp_pr_read(p_organisation_id,p_request_id) then raise exception 'This purchase request is outside your access.' using errcode='42501';end if;
 select * into r from private.purchase_requests where organisation_id=p_organisation_id and id=p_request_id;
 return jsonb_build_object('request',to_jsonb(r)-'input_hash'-'submission_id','centre',(select name from public.stock_locations where id=r.site_id),'outlet',(select name from public.locations where id=r.location_id),
 'can_process',private.pp_pr_process(p_organisation_id,r.location_id),'can_cancel',(r.created_by=auth.uid() or private.pp_pr_role(p_organisation_id,'restaurant_admin',null)) and r.state in('SUBMITTED','REVIEWED','IN_PROGRESS') and not exists(select 1 from private.purchase_request_orders where organisation_id=p_organisation_id and request_id=r.id and is_active),
 'items',(select jsonb_agg(to_jsonb(l)||jsonb_build_object('ordered',private.pp_pr_ordered(p_organisation_id,l.id)::text,'remaining',greatest(l.quantity-private.pp_pr_ordered(p_organisation_id,l.id),0)::text) order by l.position) from private.purchase_request_lines l where l.organisation_id=p_organisation_id and l.request_id=r.id),
 'events',coalesce((select jsonb_agg(to_jsonb(e)-'organisation_id'-'request_id' order by e.id) from private.purchase_request_events e where e.organisation_id=p_organisation_id and e.request_id=r.id),'[]'::jsonb),
 'orders',coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at) from(select o.id,o.reference,o.status,max(a.created_at)created_at,private.pp_order_read(p_organisation_id,o.id)can_open,jsonb_agg(jsonb_build_object('item',l.item_name,'quantity',a.quantity::text,'unit',l.unit_code) order by l.position) allocations
 from private.purchase_request_orders a join public.purchase_orders o on o.organisation_id=a.organisation_id and o.id=a.order_id join private.purchase_request_lines l on l.organisation_id=a.organisation_id and l.id=a.request_line_id
 where a.organisation_id=p_organisation_id and a.request_id=r.id and a.is_active group by o.id)q),'[]'::jsonb));
end $$;

create function public.purchase_request_register(p_organisation_id uuid,p_state text default 'ALL',p_search text default '',p_from date default null,p_to date default null,p_page integer default 1) returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;begin
 if not private.pp_pr_active(p_organisation_id) then raise exception 'Purchase request access is required.' using errcode='42501';end if;
 if p_page is null or p_page not between 1 and 100000 or p_state is null or p_state not in('ALL','SUBMITTED','REVIEWED','IN_PROGRESS','PART_ORDERED','ORDERED','DECLINED','CANCELLED','UPDATES','WORKING') or p_search is null or length(p_search)>80 or(p_from is not null and p_to is not null and p_to<p_from) then raise exception 'Choose a valid request status, date range and search up to 80 characters.' using errcode='22023';end if;
 with matching as materialized(select r.*,s.name centre,l.name outlet from private.purchase_requests r join public.stock_locations s on s.organisation_id=r.organisation_id and s.id=r.site_id join public.locations l on l.organisation_id=r.organisation_id and l.id=r.location_id
 where r.organisation_id=p_organisation_id and private.pp_pr_read(p_organisation_id,r.id) and(p_state='ALL' or r.state=p_state or(p_state='WORKING' and r.state in('REVIEWED','IN_PROGRESS','PART_ORDERED')) or(p_state='UPDATES' and private.pp_pr_updates(p_organisation_id,r.id)))
 and(p_from is null or r.submitted_on>=p_from) and(p_to is null or r.submitted_on<=p_to) and(trim(p_search)='' or position(lower(trim(p_search)) in lower(r.reference||' '||r.note||' '||r.created_label||' '||s.name))>0 or exists(select 1 from private.purchase_request_lines i where i.organisation_id=r.organisation_id and i.request_id=r.id and position(lower(trim(p_search)) in lower(i.item_name||' '||i.item_code))>0))),
 paged as(select * from matching order by case when priority='URGENT' and state not in('ORDERED','DECLINED','CANCELLED') then 0 else 1 end,created_at desc,id limit 10 offset(p_page-1)*10)
 select jsonb_build_object('total',(select count(*) from matching),'rows',coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'reference',r.reference,'date',r.submitted_on,'needed_by',r.needed_by,'priority',r.priority,'state',r.state,'centre',r.centre,'outlet',r.outlet,'created_by',r.created_label,'updated_at',r.updated_at,
 'materials',(select count(*) from private.purchase_request_lines where organisation_id=r.organisation_id and request_id=r.id),
 'seen_at',(select min(created_at) from private.purchase_request_events where organisation_id=r.organisation_id and request_id=r.id and event_type='SEEN'),
 'has_updates',private.pp_pr_updates(p_organisation_id,r.id)) order by case when r.priority='URGENT' and r.state not in('ORDERED','DECLINED','CANCELLED') then 0 else 1 end,r.created_at desc,r.id) from paged r),'[]'::jsonb)) into result;return result;
end $$;

create function public.mark_purchase_request_seen(p_organisation_id uuid,p_request_id uuid) returns void language plpgsql security definer set search_path='' as $$declare r private.purchase_requests;latest bigint;begin
 if not private.pp_pr_read(p_organisation_id,p_request_id) then raise exception 'This purchase request is outside your access.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into r from private.purchase_requests where organisation_id=p_organisation_id and id=p_request_id for update;
 if private.pp_pr_process(p_organisation_id,r.location_id) and r.created_by<>auth.uid() and not exists(select 1 from private.purchase_request_events where organisation_id=p_organisation_id and request_id=r.id and actor_id=auth.uid() and event_type='SEEN') then perform private.pp_pr_event(p_organisation_id,r.id,'SEEN');end if;
 select coalesce(max(id),0) into latest from private.purchase_request_events where organisation_id=p_organisation_id and request_id=r.id;
 insert into private.purchase_request_views values(p_organisation_id,r.id,auth.uid(),latest,clock_timestamp()) on conflict(organisation_id,request_id,user_id) do update set last_event_id=excluded.last_event_id,viewed_at=excluded.viewed_at;
end $$;

create function public.act_purchase_request(p_organisation_id uuid,p_request_id uuid,p_revision integer,p_command_id uuid,p_action text,p_note text default '') returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.purchase_requests;prior private.purchase_request_commands;digest text:=md5(jsonb_build_array(p_request_id,p_revision,p_action,p_note)::text);next_state text;result jsonb;begin
 if not private.pp_pr_read(p_organisation_id,p_request_id) then raise exception 'This purchase request is outside your access.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 if p_command_id is null or p_action is null or p_action not in('REVIEW','START','DECLINE','CANCEL','NOTE') or length(coalesce(p_note,''))>1000 then raise exception 'Choose an available action and keep notes within 1000 characters.' using errcode='22023';end if;
 select * into prior from private.purchase_request_commands where organisation_id=p_organisation_id and command_id=p_command_id;
 if found then if prior.actor_id<>auth.uid() or prior.digest<>digest then raise exception 'This action was already used. Refresh the request.' using errcode='22023';end if;return prior.result;end if;
 select * into r from private.purchase_requests where organisation_id=p_organisation_id and id=p_request_id for update;
 if r.revision is distinct from p_revision then raise exception 'This purchase request changed. Refresh before acting.' using errcode='22023';end if;
 if p_action='CANCEL' then
  if not(r.created_by=auth.uid() or private.pp_pr_role(p_organisation_id,'restaurant_admin',null)) or r.state not in('SUBMITTED','REVIEWED','IN_PROGRESS') or exists(select 1 from private.purchase_request_orders where organisation_id=p_organisation_id and request_id=r.id and is_active) then raise exception 'Only the requester or Administrator can cancel an unordered active request.' using errcode='42501';end if;next_state:='CANCELLED';
 else
  if not private.pp_pr_process(p_organisation_id,r.location_id) then raise exception 'Procurement access is required for this outlet.' using errcode='42501';end if;
  next_state:=case when p_action='REVIEW' and r.state='SUBMITTED' then 'REVIEWED' when p_action='START' and r.state='REVIEWED' then 'IN_PROGRESS' when p_action='DECLINE' and r.state in('SUBMITTED','REVIEWED','IN_PROGRESS') then 'DECLINED' when p_action='NOTE' and r.state in('REVIEWED','IN_PROGRESS','PART_ORDERED') then r.state end;
  if next_state is null then raise exception 'This action is not available at the current request status.' using errcode='22023';end if;
 end if;
 if p_action in('DECLINE','CANCEL','NOTE') and length(trim(coalesce(p_note,'')))<5 then raise exception 'Enter an explanation or progress update (at least 5 characters).' using errcode='22023';end if;
 if p_action<>'CANCEL' then perform public.mark_purchase_request_seen(p_organisation_id,r.id);end if;
 update private.purchase_requests set state=next_state,revision=revision+1,updated_at=clock_timestamp() where organisation_id=p_organisation_id and id=r.id;
 perform private.pp_pr_event(p_organisation_id,r.id,case when p_action='NOTE' then 'PROGRESS_NOTE' else next_state end,trim(coalesce(p_note,'')),jsonb_build_object('previous_state',r.state));
 result:=jsonb_build_object('id',r.id,'state',next_state);insert into private.purchase_request_commands values(p_organisation_id,p_command_id,auth.uid(),digest,result);return result;
end $$;

create function public.purchase_request_order_options(p_organisation_id uuid,p_request_id uuid,p_search text default '') returns jsonb language plpgsql stable security definer set search_path='' as $$declare r private.purchase_requests;result jsonb;begin
 select * into r from private.purchase_requests where organisation_id=p_organisation_id and id=p_request_id;
 if r.id is null or not private.pp_pr_process(p_organisation_id,r.location_id) then raise exception 'Procurement access is required for this outlet.' using errcode='42501';end if;
 if p_search is null or length(p_search)>80 then raise exception 'Search up to 80 characters.' using errcode='22023';end if;
 with orders as(select o.id,o.reference,o.revision,o.created_at,s.name supplier from public.purchase_orders o join public.suppliers s on s.organisation_id=o.organisation_id and s.id=o.supplier_id
 where o.organisation_id=p_organisation_id and o.location_id=r.location_id and o.status='ISSUED' and(trim(p_search)='' or position(lower(trim(p_search)) in lower(o.reference||' '||s.name))>0)
 and exists(select 1 from public.purchase_order_lines l join private.purchase_request_lines rl on rl.organisation_id=l.organisation_id and rl.item_id=l.item_id where l.organisation_id=p_organisation_id and l.order_id=o.id and rl.request_id=r.id and private.pp_pr_ordered(p_organisation_id,rl.id)<rl.quantity and(l.payload->>'base_quantity')::numeric>coalesce((select sum(quantity) from private.purchase_request_orders where organisation_id=p_organisation_id and order_line_id=l.id and is_active),0))
 order by o.created_at desc,o.id limit 25)
 select coalesce(jsonb_agg(to_jsonb(o)||jsonb_build_object('lines',(select jsonb_agg(jsonb_build_object('po_line_id',l.id,'request_line_id',rl.id,'item_name',rl.item_name,'unit',rl.unit_code,'remaining',(rl.quantity-private.pp_pr_ordered(p_organisation_id,rl.id))::text,
 'po_available',greatest((l.payload->>'base_quantity')::numeric-coalesce((select sum(quantity) from private.purchase_request_orders where organisation_id=p_organisation_id and order_line_id=l.id and is_active),0),0)::text) order by l.position)
 from public.purchase_order_lines l join private.purchase_request_lines rl on rl.organisation_id=l.organisation_id and rl.item_id=l.item_id where l.organisation_id=p_organisation_id and l.order_id=o.id and rl.request_id=r.id and private.pp_pr_ordered(p_organisation_id,rl.id)<rl.quantity)) order by o.created_at desc,o.id),'[]'::jsonb) into result from orders o;return result;
end $$;

create function public.link_purchase_request_order(p_organisation_id uuid,p_request_id uuid,p_revision integer,p_command_id uuid,p_order_id uuid,p_allocations jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.purchase_requests;po public.purchase_orders;pl public.purchase_order_lines;rl private.purchase_request_lines;entry jsonb;qty numeric;seen uuid[]:='{}';available numeric;prior private.purchase_request_commands;digest text:=md5(jsonb_build_array('LINK',p_request_id,p_revision,p_order_id,p_allocations)::text);result jsonb;begin
 select * into r from private.purchase_requests where organisation_id=p_organisation_id and id=p_request_id;
 if r.id is null or not private.pp_pr_process(p_organisation_id,r.location_id) then raise exception 'Procurement access is required for this outlet.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 if p_command_id is null or jsonb_typeof(p_allocations) is distinct from 'array' or jsonb_array_length(p_allocations) not between 1 and 50 or octet_length(p_allocations::text)>65536 then raise exception 'Select an issued PO and enter its matching quantities in the materials base units.' using errcode='22023';end if;
 select * into prior from private.purchase_request_commands where organisation_id=p_organisation_id and command_id=p_command_id;
 if found then if prior.actor_id<>auth.uid() or prior.digest<>digest then raise exception 'This action was already used. Refresh the request.' using errcode='22023';end if;return prior.result;end if;
 select * into r from private.purchase_requests where organisation_id=p_organisation_id and id=p_request_id for update;
 if r.revision is distinct from p_revision or r.state not in('REVIEWED','IN_PROGRESS','PART_ORDERED') then raise exception 'Review the current request before linking orders, and refresh after any changes.' using errcode='22023';end if;
 select * into po from public.purchase_orders where organisation_id=p_organisation_id and id=p_order_id and status='ISSUED' and location_id=r.location_id for update;
 if po.id is null then raise exception 'Choose an issued PO for this request outlet.' using errcode='22023';end if;
 for entry in select value from jsonb_array_elements(p_allocations) loop
  select * into pl from public.purchase_order_lines where organisation_id=p_organisation_id and order_id=po.id and id=(entry->>'po_line_id')::uuid;
  select * into rl from private.purchase_request_lines where organisation_id=p_organisation_id and request_id=r.id and id=(entry->>'request_line_id')::uuid;
  if pl.id is null or rl.id is null or pl.item_id<>rl.item_id or pl.id=any(seen) or not exists(select 1 from public.items where organisation_id=p_organisation_id and id=rl.item_id and base_uom_id=rl.uom_id) then raise exception 'Match each PO line once to the same requested material and base unit.' using errcode='22023';end if;
  qty:=private.pp_stock_number(entry->>'quantity',false);
  select (pl.payload->>'base_quantity')::numeric-coalesce(sum(quantity),0) into available from private.purchase_request_orders where organisation_id=p_organisation_id and order_line_id=pl.id and is_active;
  if qty>available or qty>rl.quantity-private.pp_pr_ordered(p_organisation_id,rl.id) then raise exception 'Linked quantities cannot exceed the outstanding request or the unallocated PO quantity.' using errcode='22023';end if;
  if exists(select 1 from private.purchase_request_orders where organisation_id=p_organisation_id and request_line_id=rl.id and order_line_id=pl.id and is_active) then raise exception 'This PO line is already linked. Unlink the PO before correcting its allocation.' using errcode='22023';end if;
  insert into private.purchase_request_orders(organisation_id,request_id,request_line_id,order_id,order_line_id,quantity,order_revision,linked_by) values(p_organisation_id,r.id,rl.id,po.id,pl.id,qty,po.revision,auth.uid());seen:=array_append(seen,pl.id);
 end loop;
 perform public.mark_purchase_request_seen(p_organisation_id,r.id);
 perform private.pp_pr_restate(p_organisation_id,r.id);
 perform private.pp_pr_event(p_organisation_id,r.id,'PO_LINKED','',jsonb_build_object('order_id',po.id,'reference',po.reference,'order_revision',po.revision,'allocations',p_allocations));
 result:=jsonb_build_object('id',r.id,'state',(select state from private.purchase_requests where id=r.id));insert into private.purchase_request_commands values(p_organisation_id,p_command_id,auth.uid(),digest,result);return result;
end $$;

create function public.unlink_purchase_request_order(p_organisation_id uuid,p_request_id uuid,p_revision integer,p_command_id uuid,p_order_id uuid,p_reason text) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.purchase_requests;prior private.purchase_request_commands;digest text:=md5(jsonb_build_array('UNLINK',p_request_id,p_revision,p_order_id,p_reason)::text);result jsonb;allocations jsonb;begin
 select * into r from private.purchase_requests where organisation_id=p_organisation_id and id=p_request_id;
 if r.id is null or not private.pp_pr_process(p_organisation_id,r.location_id) then raise exception 'Procurement access is required for this outlet.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 if p_command_id is null or length(trim(coalesce(p_reason,''))) not between 5 and 1000 then raise exception 'Explain why this PO link is being removed (5 to 1000 characters).' using errcode='22023';end if;
 select * into prior from private.purchase_request_commands where organisation_id=p_organisation_id and command_id=p_command_id;
 if found then if prior.actor_id<>auth.uid() or prior.digest<>digest then raise exception 'This action was already used. Refresh the request.' using errcode='22023';end if;return prior.result;end if;
 select * into r from private.purchase_requests where organisation_id=p_organisation_id and id=p_request_id for update;
 if r.revision is distinct from p_revision then raise exception 'This request changed. Refresh before removing the link.' using errcode='22023';end if;
 select jsonb_agg(to_jsonb(a)) into allocations from private.purchase_request_orders a where organisation_id=p_organisation_id and request_id=r.id and order_id=p_order_id and is_active;
 if allocations is null then raise exception 'This PO is not currently linked to the request.' using errcode='22023';end if;
 update private.purchase_request_orders set is_active=false,unlinked_by=auth.uid(),unlinked_at=clock_timestamp() where organisation_id=p_organisation_id and request_id=r.id and order_id=p_order_id and is_active;
 perform public.mark_purchase_request_seen(p_organisation_id,r.id);
 perform private.pp_pr_restate(p_organisation_id,r.id);perform private.pp_pr_event(p_organisation_id,r.id,'PO_UNLINKED',trim(p_reason),jsonb_build_object('order_id',p_order_id,'reference',(select reference from public.purchase_orders where id=p_order_id),'allocations',allocations));
 result:=jsonb_build_object('id',r.id,'state',(select state from private.purchase_requests where id=r.id));insert into private.purchase_request_commands values(p_organisation_id,p_command_id,auth.uid(),digest,result);return result;
end $$;

create function private.pp_pr_guard_order_allocation() returns trigger language plpgsql security definer set search_path='' as $$declare allocated numeric;begin
 select coalesce(sum(quantity),0) into allocated from private.purchase_request_orders where organisation_id=old.organisation_id and order_line_id=old.id and is_active;
 if allocated>0 and(new.item_id<>old.item_id or new.uom_id<>old.uom_id or coalesce((new.payload->>'base_quantity')::numeric,0)<allocated) then raise exception 'This PO quantity is allocated to purchase requests. Correct the request links before reducing it below the allocated quantity.' using errcode='22023';end if;return new;
end $$;
create trigger purchase_request_allocation_guard before update on public.purchase_order_lines for each row execute function private.pp_pr_guard_order_allocation();

create function private.pp_pr_access(org uuid) returns boolean language sql stable security definer set search_path='' as $$select private.pp_pr_active(org) and exists(select 1 from public.organisation_memberships m join public.membership_roles r on r.organisation_id=m.organisation_id and r.membership_id=m.id where m.organisation_id=org and m.user_id=auth.uid() and m.status='active' and r.role_code in('inventory_manager','procurement','restaurant_admin','ceo','finance','operations'));$$;
create function public.purchase_request_workspace(p_organisation_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;begin
 if not private.pp_pr_active(p_organisation_id) then raise exception 'Active restaurant membership is required.' using errcode='42501';end if;
 with requests as materialized(select r.*,private.pp_pr_process(p_organisation_id,r.location_id)process,private.pp_pr_send(p_organisation_id,r.site_id,r.location_id)send,private.pp_pr_updates(p_organisation_id,r.id)updates from private.purchase_requests r where r.organisation_id=p_organisation_id and private.pp_pr_read(p_organisation_id,r.id)),
 queues as(select 'purchase-request-review' id,'Purchase requests awaiting review' label,count(*) count,'SUBMITTED' state,1 priority from requests where process and state='SUBMITTED'
 union all select 'purchase-request-working','Purchase requests being processed',count(*),'WORKING',2 from requests where process and state in('REVIEWED','IN_PROGRESS','PART_ORDERED')
 union all select 'purchase-request-waiting','Purchase requests awaiting Procurement review',count(*),'SUBMITTED',2 from requests where send and not process and state='SUBMITTED'
 union all select 'purchase-request-updates','Updates on your purchase requests',count(*),'UPDATES',1 from requests where send and updates)
 select jsonb_build_object('access',private.pp_pr_access(p_organisation_id),'queues',coalesce((select jsonb_agg(to_jsonb(q)) from queues q where q.count>0),'[]'::jsonb)) into result;return result;
end $$;
-- Add the module to the existing role-specific sidebar; do not change existing capabilities.
alter function public.workspace_navigation_access(uuid) rename to pp_nav_before_purchase_requests;
alter function public.pp_nav_before_purchase_requests(uuid) set schema private;
revoke all on function private.pp_nav_before_purchase_requests(uuid) from public,anon,authenticated;
create function public.workspace_navigation_access(p_organisation_id uuid) returns jsonb language sql stable security definer set search_path='' as $$select private.pp_nav_before_purchase_requests(p_organisation_id)||jsonb_build_object('purchaseRequests',private.pp_pr_access(p_organisation_id));$$;

do $$declare signature regprocedure;begin
 for signature in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='private' and(p.proname like 'pp_pr_%') loop execute format('revoke all on function %s from public,anon,authenticated',signature);end loop;
 for signature in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname in('purchase_request_options','submit_purchase_request','get_purchase_request','purchase_request_register','mark_purchase_request_seen','act_purchase_request','purchase_request_order_options','link_purchase_request_order','unlink_purchase_request_order','purchase_request_workspace','workspace_navigation_access') loop execute format('revoke all on function %s from public,anon',signature);execute format('grant execute on function %s to authenticated',signature);end loop;
end $$;
notify pgrst,'reload schema';
commit;
