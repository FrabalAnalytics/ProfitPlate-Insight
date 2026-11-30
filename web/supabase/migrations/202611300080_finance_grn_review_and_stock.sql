-- PO-linked GRNs: Inventory records delivery; independent management review
-- approves and posts accepted stock atomically from the GRN itself.
-- Existing posted stock and historical receiving prices remain unchanged.
begin;
create table private.grn_stock_reviews(
 organisation_id uuid not null references public.organisations(id),receipt_id uuid not null,
 state text not null default 'PENDING' check(state in('PENDING','POSTING','APPROVED','REJECTED','LEGACY_POSTED')),
 site_id uuid,stock_document_id uuid,submitted_by uuid not null references auth.users(id),submitted_at timestamptz not null,
 reviewed_by uuid references auth.users(id),reviewed_at timestamptz,review_note text,reviewed_comparison jsonb,request_id uuid,input_hash text,
 primary key(organisation_id,receipt_id),
 foreign key(organisation_id,receipt_id) references public.goods_receipts(organisation_id,id),
 foreign key(organisation_id,site_id) references public.stock_locations(organisation_id,id),
 foreign key(organisation_id,stock_document_id) references public.stock_documents(organisation_id,id)
);
alter table private.grn_stock_reviews enable row level security;
revoke all on private.grn_stock_reviews from public,anon,authenticated;
create index grn_review_pending on private.grn_stock_reviews(organisation_id,state,submitted_at);

-- Preserve posted records. Older unposted GRNs enter the review queue without
-- creating stock or pretending that a Finance review already happened.
insert into private.grn_stock_reviews(organisation_id,receipt_id,state,site_id,stock_document_id,submitted_by,submitted_at)
select g.organisation_id,g.id,case when d.state='POSTED' then 'LEGACY_POSTED' else 'PENDING' end,d.destination_id,d.id,g.created_by,g.created_at
from public.goods_receipts g left join lateral(select * from public.stock_documents d where d.organisation_id=g.organisation_id and d.receipt_id=g.id and d.state<>'CANCELLED' order by d.created_at desc limit 1)d on true;

create function private.pp_grn_reviewer(org uuid,outlet uuid,site uuid default null) returns boolean language sql stable security definer set search_path='' as $$
 select (private.pp_stock_role(org,'finance',outlet) or private.pp_stock_role(org,'ceo',outlet) or private.pp_stock_role(org,'restaurant_admin',outlet)
 or(private.pp_operations(org,outlet) and(site is null or private.pp_operations_site(org,site))));
$$;
revoke all on function private.pp_grn_reviewer(uuid,uuid,uuid) from public,anon,authenticated;

alter function public.record_goods_receipt(uuid,uuid,uuid,jsonb,jsonb,boolean) rename to pp_record_grn_before_stock_review;
alter function public.pp_record_grn_before_stock_review(uuid,uuid,uuid,jsonb,jsonb,boolean) set schema private;
revoke all on function private.pp_record_grn_before_stock_review(uuid,uuid,uuid,jsonb,jsonb,boolean) from public,anon,authenticated;
create function public.record_goods_receipt(p_organisation_id uuid,p_order_id uuid,p_request_id uuid,p_document jsonb,p_lines jsonb,p_confirmed boolean) returns uuid language plpgsql security definer set search_path='' as $$
declare result uuid;site uuid;outlet uuid;begin
 result:=private.pp_record_grn_before_stock_review(p_organisation_id,p_order_id,p_request_id,p_document,p_lines,p_confirmed);
 select location_id into outlet from public.purchase_orders where organisation_id=p_organisation_id and id=p_order_id;
 site:=nullif(p_document->>'stock_site_id','')::uuid;
 if site is not null and not exists(select 1 from public.stock_locations s where s.organisation_id=p_organisation_id and s.id=site and s.is_active and(s.outlet_id is null or s.outlet_id=outlet) and private.pp_stock_site(p_organisation_id,s.id,'inventory') and private.pp_stock_site(p_organisation_id,s.id,'request')) then raise exception 'Choose an available receiving stock centre for this outlet.' using errcode='22023';end if;
 insert into private.grn_stock_reviews(organisation_id,receipt_id,site_id,submitted_by,submitted_at)
 select p_organisation_id,result,site,g.created_by,g.created_at from public.goods_receipts g where g.organisation_id=p_organisation_id and g.id=result on conflict do nothing;
 return result;
end $$;
revoke all on function public.record_goods_receipt(uuid,uuid,uuid,jsonb,jsonb,boolean) from public,anon;
grant execute on function public.record_goods_receipt(uuid,uuid,uuid,jsonb,jsonb,boolean) to authenticated;

create function public.grn_receiving_centres(p_organisation_id uuid,p_order_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$declare outlet uuid;r jsonb;begin
 if not private.pp_order_read(p_organisation_id,p_order_id) then raise exception 'Purchase Order unavailable.' using errcode='42501';end if;
 select location_id into outlet from public.purchase_orders where organisation_id=p_organisation_id and id=p_order_id;
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) order by s.name,s.id),'[]'::jsonb) into r from public.stock_locations s where s.organisation_id=p_organisation_id and s.is_active and(s.outlet_id is null or s.outlet_id=outlet) and private.pp_stock_site(p_organisation_id,s.id,'inventory') and private.pp_stock_site(p_organisation_id,s.id,'request');return r;
end $$;

create function public.grn_stock_review(p_organisation_id uuid,p_receipt_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare g public.goods_receipts;o public.purchase_orders;r private.grn_stock_reviews;lines jsonb;sites jsonb;packet jsonb;financial boolean;reviewer boolean;begin
 select * into g from public.goods_receipts where organisation_id=p_organisation_id and id=p_receipt_id;
 if g.id is null or not private.pp_order_read(p_organisation_id,g.order_id) then raise exception 'GRN unavailable.' using errcode='42501';end if;
 select * into o from public.purchase_orders where organisation_id=p_organisation_id and id=g.order_id;
 select * into r from private.grn_stock_reviews where organisation_id=p_organisation_id and receipt_id=p_receipt_id;
 reviewer:=private.pp_grn_reviewer(p_organisation_id,o.location_id,r.site_id) and g.created_by<>auth.uid();financial:=private.pp_reference_price_read(p_organisation_id) or reviewer;
 with facts as materialized(select * from private.pp_received_costs_before_grn_review(p_organisation_id,(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id)) where receipt_id=g.id),details as(
  select l.id,l.item_id,l.payload->>'item_name' name,l.payload->>'unit_code' unit,l.quantity ordered,coalesce(x.accepted,0) accepted,coalesce(x.rejected,0) rejected,coalesce(x.rejection_reason,'') reason,
  coalesce((select sum(a.accepted) from public.goods_receipt_lines a where a.organisation_id=p_organisation_id and a.order_line_id=l.id and a.receipt_id<>g.id and not private.pp_receipt_voided(p_organisation_id,a.receipt_id)),0) other_received,
  (l.payload->>'net_amount')::numeric/nullif(l.quantity,0) po_cost,
  coalesce((select sum(f.net_amount)/nullif(sum(f.base_quantity),0)*(l.payload->>'conversion_factor')::numeric from facts f where f.receipt_line_id=x.id),(l.payload->>'net_amount')::numeric/nullif(l.quantity,0)) received_cost
  from public.purchase_order_lines l left join public.goods_receipt_lines x on x.organisation_id=l.organisation_id and x.receipt_id=g.id and x.order_line_id=l.id where l.organisation_id=p_organisation_id and l.order_id=g.order_id
 ) select jsonb_agg(jsonb_build_object('id',id,'item_id',item_id,'name',name,'unit',unit,'ordered',ordered::text,'accepted',accepted::text,'rejected',rejected::text,'other_received',other_received::text,'outstanding',greatest(0,ordered-other_received-accepted)::text,'reason',reason,'po_unit_cost',case when financial then po_cost::text end,'grn_unit_cost',case when financial then received_cost::text end,'net_value',case when financial then(accepted*received_cost)::text end) order by name,id) into lines from details;
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) order by s.name,s.id),'[]'::jsonb) into sites from public.stock_locations s where s.organisation_id=p_organisation_id and s.is_active and(s.outlet_id is null or s.outlet_id=o.location_id) and private.pp_grn_reviewer(p_organisation_id,o.location_id,s.id);
 packet:=jsonb_build_object('id',g.id,'order_id',o.id,'po_reference',o.reference,'reference',g.reference,'delivery_reference',g.delivery_reference,'date',g.received_on,'supplier',o.payload->'header'->>'supplier_name','outlet',o.payload->'header'->>'location_name','currency',o.payload->'header'->>'currency','received_by',g.created_label,'state',case when r.state='REJECTED' then 'REJECTED' when private.pp_receipt_voided(p_organisation_id,g.id) then 'VOIDED' else coalesce(r.state,'PENDING') end,'site_id',r.site_id,'site_name',(select name from public.stock_locations where organisation_id=p_organisation_id and id=r.site_id),'stock_document_id',r.stock_document_id,'reviewed_by',(select coalesce(nullif(m.display_name,''),'Management colleague') from public.organisation_memberships m where m.organisation_id=p_organisation_id and m.user_id=r.reviewed_by),'reviewed_at',r.reviewed_at,'review_note',r.review_note,'can_review',reviewer and r.state='PENDING' and not private.pp_receipt_voided(p_organisation_id,g.id) and not exists(select 1 from public.goods_receipt_void_requests v where v.organisation_id=p_organisation_id and v.receipt_id=g.id and v.state='PENDING'),'financial',financial,'sites',sites,'lines',lines);
 return packet||jsonb_build_object('evidence',md5(packet::text));
end $$;

create function public.review_grn_and_post_stock(p_organisation_id uuid,p_receipt_id uuid,p_request_id uuid,p_evidence text,p_site_id uuid,p_decision text,p_note text) returns uuid language plpgsql security definer set search_path='' as $$
declare g public.goods_receipts;o public.purchase_orders;r private.grn_stock_reviews;packet jsonb;d public.stock_documents;lines jsonb;line jsonb;doc uuid;digest text;begin
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into g from public.goods_receipts where organisation_id=p_organisation_id and id=p_receipt_id;
 select * into o from public.purchase_orders where organisation_id=p_organisation_id and id=g.order_id;
 if g.id is null or not private.pp_grn_reviewer(p_organisation_id,o.location_id,p_site_id) or g.created_by=auth.uid() then raise exception 'A different Finance or authorised management colleague must review this GRN.' using errcode='42501';end if;
 if p_request_id is null or p_decision not in('APPROVE','REJECT') or p_decision is null or length(coalesce(p_note,''))>1000 or(p_decision='REJECT' and length(trim(coalesce(p_note,'')))=0) then raise exception 'Choose a decision and explain any rejection.' using errcode='22023';end if;
 select * into r from private.grn_stock_reviews where organisation_id=p_organisation_id and receipt_id=p_receipt_id for update;
 digest:=md5(jsonb_build_array(p_decision,p_site_id,p_note,p_evidence)::text);
 if r.state in('APPROVED','REJECTED') and r.request_id=p_request_id and r.reviewed_by=auth.uid() and r.input_hash=digest then return r.stock_document_id;end if;
 if r.state is distinct from 'PENDING' then raise exception 'This GRN is already reviewed or posted. Refresh its status.' using errcode='22023';end if;
 if private.pp_receipt_voided(p_organisation_id,g.id) or exists(select 1 from public.goods_receipt_void_requests where organisation_id=p_organisation_id and receipt_id=g.id and state='PENDING') then raise exception 'Resolve the GRN void decision before reviewing stock.' using errcode='22023';end if;
 packet:=public.grn_stock_review(p_organisation_id,p_receipt_id);
 if p_evidence is distinct from packet->>'evidence' then raise exception 'The PO or GRN changed. Refresh and review the current comparison.' using errcode='22023';end if;
 select * into d from public.stock_documents where organisation_id=p_organisation_id and receipt_id=g.id and state<>'CANCELLED' order by created_at desc limit 1 for update;
 if d.state='POSTED' then raise exception 'This GRN already changed stock. Review its existing posting; do not add it again.' using errcode='22023';end if;
 if p_decision='REJECT' then
  if d.id is not null then update public.stock_documents set state='CANCELLED',decision_note=p_note where id=d.id;end if;
  update private.grn_stock_reviews set state='REJECTED',reviewed_comparison=packet,reviewed_by=auth.uid(),reviewed_at=clock_timestamp(),review_note=trim(p_note),request_id=p_request_id,input_hash=digest where organisation_id=p_organisation_id and receipt_id=g.id;
  insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'GRN_STOCK_REJECTED',auth.uid(),g.id,jsonb_build_object('note',p_note));return null;
 end if;
 if not exists(select 1 from public.stock_locations s where s.organisation_id=p_organisation_id and s.id=p_site_id and s.is_active and(s.outlet_id is null or s.outlet_id=o.location_id)) or(r.site_id is not null and r.site_id<>p_site_id) or(d.id is not null and d.destination_id<>p_site_id) then raise exception 'Choose the GRN receiving centre. Existing centre assignments cannot be changed during approval.' using errcode='22023';end if;
 select coalesce(jsonb_agg(jsonb_build_object('item_id',q.item_id,'quantity',q.qty::text) order by q.item_id),'[]'::jsonb) into lines from(select l.item_id,round(sum(x.accepted*(l.payload->>'conversion_factor')::numeric),12) qty from public.goods_receipt_lines x join public.purchase_order_lines l on l.organisation_id=x.organisation_id and l.id=x.order_line_id where x.organisation_id=p_organisation_id and x.receipt_id=g.id and x.accepted>0 group by l.item_id)q;
 if exists(select 1 from jsonb_array_elements(lines)x where not private.pp_centre_material(p_organisation_id,p_site_id,(x->>'item_id')::uuid)) then raise exception 'Assign every received material to this centre before approving its GRN.' using errcode='22023';end if;
 if jsonb_array_length(lines)>0 then
  lines:=private.pp_stock_lines(p_organisation_id,lines);
  if d.id is not null and exists(select 1 from jsonb_array_elements(lines)x full join jsonb_array_elements(d.lines)y on x->>'item_id'=y->>'item_id' where x is null or y is null or(x->>'quantity')::numeric<>(y->>'quantity')::numeric) then raise exception 'The saved stock request differs from this GRN. Resolve it before approval.' using errcode='22023';end if;
  doc:=coalesce(d.id,gen_random_uuid());
  if d.id is null then insert into public.stock_documents(id,organisation_id,request_id,input_hash,reference,kind,state,destination_id,receipt_id,document_date,note,lines,created_by) values(doc,p_organisation_id,p_request_id,digest,'GRN-STK-'||upper(substr(replace(g.id::text,'-',''),1,12)),'GRN','REQUESTED',p_site_id,g.id,g.received_on,'Finance review of '||g.reference,lines,g.created_by);end if;
  update private.grn_stock_reviews set state='POSTING',reviewed_comparison=packet,site_id=p_site_id,stock_document_id=doc,reviewed_by=auth.uid(),reviewed_at=clock_timestamp(),review_note=coalesce(nullif(trim(p_note),''),'PO and GRN reviewed.'),request_id=p_request_id,input_hash=digest where organisation_id=p_organisation_id and receipt_id=g.id;
  for line in select value from jsonb_array_elements(lines) loop perform private.pp_stock_entry(p_organisation_id,doc,p_site_id,(line->>'item_id')::uuid,(line->>'quantity')::numeric,g.received_on);end loop;
  update public.stock_documents set state='POSTED',document_date=g.received_on,approved_by=auth.uid(),approved_at=clock_timestamp(),completed_by=auth.uid(),completed_at=clock_timestamp(),decision_note=coalesce(nullif(trim(p_note),''),'PO and GRN reviewed; accepted stock posted.') where id=doc;
 end if;
 update private.grn_stock_reviews set state='APPROVED',reviewed_comparison=packet,site_id=p_site_id,stock_document_id=doc,reviewed_by=auth.uid(),reviewed_at=clock_timestamp(),review_note=coalesce(nullif(trim(p_note),''),'PO and GRN reviewed.'),request_id=p_request_id,input_hash=digest where organisation_id=p_organisation_id and receipt_id=g.id;
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'GRN_APPROVED_AND_POSTED',auth.uid(),g.id,jsonb_build_object('stock_document_id',doc,'site_id',p_site_id,'note',p_note));return doc;
end $$;

-- Remove obsolete stock actions from documents and their task queues.
alter function private.pp_stock_packet(uuid,uuid) rename to pp_stock_packet_before_grn_review;
revoke all on function private.pp_stock_packet_before_grn_review(uuid,uuid) from public,anon,authenticated;
create function private.pp_stock_packet(org uuid,doc uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$declare packet jsonb;begin
 packet:=private.pp_stock_packet_before_grn_review(org,doc);
 if packet->>'kind'='GRN' or exists(select 1 from private.direct_receiving_documents d where d.organisation_id=org and d.stock_document_id=doc) then
  packet:=packet||jsonb_build_object('actions','{}'::jsonb);
 end if;return packet;
end $$;
revoke all on function private.pp_stock_packet(uuid,uuid) from public,anon,authenticated;

-- Old manual stock paths cannot bypass the independent GRN review.
alter function public.request_stock_document(uuid,uuid,jsonb,jsonb) rename to pp_request_before_grn_review;
alter function public.pp_request_before_grn_review(uuid,uuid,jsonb,jsonb) set schema private;
revoke all on function private.pp_request_before_grn_review(uuid,uuid,jsonb,jsonb) from public,anon,authenticated;
create function public.request_stock_document(p_organisation_id uuid,p_request_id uuid,p_document jsonb,p_lines jsonb) returns uuid language plpgsql security definer set search_path='' as $$begin
 if p_document->>'kind'='GRN' then raise exception 'This GRN awaits independent review in Goods Received Notes. Approval there posts its accepted stock automatically.' using errcode='22023';end if;
 return private.pp_request_before_grn_review(p_organisation_id,p_request_id,p_document,p_lines);
end $$;
alter function public.stock_document_action(uuid,uuid,text,text,jsonb) rename to pp_stock_action_before_grn_review;
alter function public.pp_stock_action_before_grn_review(uuid,uuid,text,text,jsonb) set schema private;
revoke all on function private.pp_stock_action_before_grn_review(uuid,uuid,text,text,jsonb) from public,anon,authenticated;
create function public.stock_document_action(p_organisation_id uuid,p_document_id uuid,p_action text,p_note text,p_received jsonb default null) returns uuid language plpgsql security definer set search_path='' as $$begin
 if exists(select 1 from public.stock_documents where organisation_id=p_organisation_id and id=p_document_id and(kind='GRN' or(kind='DIRECT_RECEIPT' and exists(select 1 from private.direct_grn_stock_reviews r where r.organisation_id=p_organisation_id and r.stock_document_id=p_document_id)))) and p_action in('APPROVE','DECLINE','POST','CANCEL') then raise exception 'Review this GRN in Goods Received Notes. Independent approval posts stock in one step.' using errcode='22023';end if;
 return private.pp_stock_action_before_grn_review(p_organisation_id,p_document_id,p_action,p_note,p_received);
end $$;
-- Direct priced GRNs receive the same independent approval control.
create table private.direct_grn_stock_reviews(
 organisation_id uuid not null references public.organisations(id),receipt_id uuid not null,
 state text not null default 'PENDING' check(state in('PENDING','POSTING','APPROVED','REJECTED','LEGACY_POSTED')),
 site_id uuid,stock_document_id uuid,submitted_by uuid not null references auth.users(id),submitted_at timestamptz not null,
 reviewed_by uuid references auth.users(id),reviewed_at timestamptz,review_note text,reviewed_comparison jsonb,request_id uuid,input_hash text,
 primary key(organisation_id,receipt_id),foreign key(organisation_id,receipt_id) references private.direct_receiving_documents(organisation_id,id),
 foreign key(organisation_id,site_id) references public.stock_locations(organisation_id,id),foreign key(organisation_id,stock_document_id) references public.stock_documents(organisation_id,id)
);
alter table private.direct_grn_stock_reviews enable row level security;
revoke all on private.direct_grn_stock_reviews from public,anon,authenticated;
create index direct_grn_review_pending on private.direct_grn_stock_reviews(organisation_id,state,submitted_at);
insert into private.direct_grn_stock_reviews(organisation_id,receipt_id,state,site_id,stock_document_id,submitted_by,submitted_at)
select r.organisation_id,r.id,case when d.state='POSTED' then 'LEGACY_POSTED' else 'PENDING' end,r.site_id,r.stock_document_id,r.received_by,r.received_at from private.direct_receiving_documents r left join public.stock_documents d on d.organisation_id=r.organisation_id and d.id=r.stock_document_id where r.state='RECEIVED';
alter function public.confirm_direct_receiving(uuid,uuid,integer,date,uuid,text,jsonb,boolean) rename to pp_confirm_direct_before_finance;
alter function public.pp_confirm_direct_before_finance(uuid,uuid,integer,date,uuid,text,jsonb,boolean) set schema private;
revoke all on function private.pp_confirm_direct_before_finance(uuid,uuid,integer,date,uuid,text,jsonb,boolean) from public,anon,authenticated;
create function public.confirm_direct_receiving(p_organisation_id uuid,p_id uuid,p_revision integer,p_date date,p_site_id uuid,p_submitter text,p_lines jsonb,p_confirmed boolean) returns uuid language plpgsql security definer set search_path='' as $$declare v_receipt uuid;begin
 v_receipt:=private.pp_confirm_direct_before_finance(p_organisation_id,p_id,p_revision,p_date,p_site_id,p_submitter,p_lines,p_confirmed);
 insert into private.direct_grn_stock_reviews(organisation_id,receipt_id,site_id,stock_document_id,submitted_by,submitted_at) select r.organisation_id,r.id,r.site_id,r.stock_document_id,r.received_by,r.received_at from private.direct_receiving_documents r where r.organisation_id=p_organisation_id and r.id=v_receipt on conflict do nothing;return v_receipt;
end $$;

create function private.pp_direct_grn_review(org uuid,receipt uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare d private.direct_receiving_documents;r private.direct_grn_stock_reviews;packet jsonb;lines jsonb;financial boolean;reviewer boolean;begin
 select * into d from private.direct_receiving_documents where organisation_id=org and id=receipt and state='RECEIVED';
 if d.id is null or not(private.pp_direct_receiving_read(org,receipt) or private.pp_grn_reviewer(org,d.outlet_id,d.site_id)) then raise exception 'GRN unavailable.' using errcode='42501';end if;
 select * into r from private.direct_grn_stock_reviews where organisation_id=org and receipt_id=receipt;
 reviewer:=private.pp_grn_reviewer(org,d.outlet_id,d.site_id) and d.received_by<>auth.uid();financial:=private.pp_reference_price_read(org) or reviewer;
 with facts as materialized(select * from private.pp_received_costs_before_grn_review(org,(select(now() at time zone time_zone)::date from public.organisations where id=org)) where receipt_id=receipt),details as(
 select l.*,(l.payload->>'quantity')::numeric quantity,coalesce((select sum(f.net_amount)/nullif(sum(f.base_quantity),0)*(l.payload->>'conversion_factor')::numeric from facts f where f.receipt_line_id=l.id),(l.payload->>'net_amount')::numeric/nullif((l.payload->>'quantity')::numeric,0)) net_cost from private.direct_receiving_lines l where l.organisation_id=org and l.document_id=receipt)
 select jsonb_agg(jsonb_build_object('id',id,'item_id',item_id,'name',payload->>'item_name','unit',payload->>'unit_code','ordered',quantity::text,'accepted',accepted::text,'rejected',rejected::text,'other_received','0','outstanding',greatest(0,quantity-accepted)::text,'reason',rejection_reason,'po_unit_cost',null,'grn_unit_cost',case when financial then net_cost::text end,'net_value',case when financial then(accepted*net_cost)::text end) order by position) into lines from details;
 packet:=jsonb_build_object('id',d.id,'kind','DIRECT','order_id',null,'po_reference',null,'reference',d.reference,'delivery_reference',d.source_reference,'date',d.received_on,'supplier',d.payload->'header'->>'supplier_name','outlet',d.payload->'header'->>'location_name','currency',d.payload->'header'->>'currency','received_by',d.submitter_name,'state',r.state,'site_id',d.site_id,'site_name',(select name from public.stock_locations where organisation_id=org and id=d.site_id),'stock_document_id',r.stock_document_id,'reviewed_by',(select coalesce(nullif(m.display_name,''),'Management colleague') from public.organisation_memberships m where m.organisation_id=org and m.user_id=r.reviewed_by),'reviewed_at',r.reviewed_at,'review_note',r.review_note,'can_review',reviewer and r.state='PENDING','financial',financial,'sites','[]'::jsonb,'lines',lines);
 return packet||jsonb_build_object('evidence',md5(packet::text));
end $$;
alter function public.grn_stock_review(uuid,uuid) rename to pp_po_grn_review;
alter function public.pp_po_grn_review(uuid,uuid) set schema private;
revoke all on function private.pp_po_grn_review(uuid,uuid),private.pp_direct_grn_review(uuid,uuid) from public,anon,authenticated;
create function public.grn_stock_review(p_organisation_id uuid,p_receipt_id uuid,p_kind text default 'PO') returns jsonb language plpgsql stable security definer set search_path='' as $$begin
 if p_kind='DIRECT' then return private.pp_direct_grn_review(p_organisation_id,p_receipt_id);elsif p_kind='PO' then return private.pp_po_grn_review(p_organisation_id,p_receipt_id);end if;raise exception 'Choose a valid GRN type.' using errcode='22023';
end $$;

create function private.pp_approve_direct_grn(org uuid,receipt uuid,token uuid,evidence text,site uuid,decision text,v_note text) returns uuid language plpgsql security definer set search_path='' as $$
declare r private.direct_grn_stock_reviews;g private.direct_receiving_documents;d public.stock_documents;packet jsonb;lines jsonb;l jsonb;digest text;begin
 perform 1 from public.organisations where id=org for update;
 select * into g from private.direct_receiving_documents where organisation_id=org and id=receipt and state='RECEIVED';
 if g.id is null or not private.pp_grn_reviewer(org,g.outlet_id,g.site_id) or g.received_by=auth.uid() then raise exception 'A different Finance or authorised management colleague must review this GRN.' using errcode='42501';end if;
 if token is null or decision is null or decision not in('APPROVE','REJECT') or length(coalesce(v_note,''))>1000 or(decision='REJECT' and trim(coalesce(v_note,''))='') then raise exception 'Choose a decision and explain any rejection.' using errcode='22023';end if;
 select * into r from private.direct_grn_stock_reviews where organisation_id=org and receipt_id=receipt for update;digest:=md5(jsonb_build_array(decision,site,v_note,evidence)::text);
 if r.state in('APPROVED','REJECTED') and r.request_id=token and r.reviewed_by=auth.uid() and r.input_hash=digest then return r.stock_document_id;end if;
 if r.state is distinct from 'PENDING' then raise exception 'This GRN is already reviewed or posted. Refresh its status.' using errcode='22023';end if;
 packet:=private.pp_direct_grn_review(org,receipt);if evidence is distinct from packet->>'evidence' then raise exception 'The GRN changed. Refresh and review its current quantities and prices.' using errcode='22023';end if;
 select * into d from public.stock_documents where organisation_id=org and id=g.stock_document_id for update;
 if d.state='POSTED' then raise exception 'This GRN already changed stock. Do not post it again.' using errcode='22023';end if;
 if decision='REJECT' then
  if d.id is not null then update public.stock_documents set state='CANCELLED',decision_note=v_note where id=d.id;end if;
  update private.direct_grn_stock_reviews set state='REJECTED',reviewed_comparison=packet,reviewed_by=auth.uid(),reviewed_at=clock_timestamp(),review_note=trim(v_note),request_id=token,input_hash=digest where organisation_id=org and receipt_id=receipt;
 else
  if site is distinct from g.site_id or not exists(select 1 from public.stock_locations s where s.organisation_id=org and s.id=site and s.is_active) then raise exception 'Use the GRN receiving centre.' using errcode='22023';end if;
  select coalesce(jsonb_agg(jsonb_build_object('item_id',q.item_id,'quantity',q.quantity::text) order by q.item_id),'[]'::jsonb) into lines from(select x.item_id,round(sum(x.accepted*(x.payload->>'conversion_factor')::numeric),12) quantity from private.direct_receiving_lines x where x.organisation_id=org and x.document_id=receipt and x.accepted>0 group by x.item_id)q;
  if exists(select 1 from jsonb_array_elements(lines)x where not private.pp_centre_material(org,site,(x->>'item_id')::uuid)) then raise exception 'Assign every received material to the receiving centre before approval.' using errcode='22023';end if;
  if jsonb_array_length(lines)>0 and(d.id is null or d.state not in('REQUESTED','APPROVED') or exists(select 1 from jsonb_array_elements(lines)x full join jsonb_array_elements(d.lines)y on x->>'item_id'=y->>'item_id' where x is null or y is null or(x->>'quantity')::numeric<>(y->>'quantity')::numeric)) then raise exception 'The linked stock receipt differs from the GRN. Resolve it before approval.' using errcode='22023';end if;
  update private.direct_grn_stock_reviews set state='POSTING',reviewed_comparison=packet,reviewed_by=auth.uid(),reviewed_at=clock_timestamp(),review_note=coalesce(nullif(trim(v_note),''),'GRN reviewed.'),request_id=token,input_hash=digest where organisation_id=org and receipt_id=receipt;
  for l in select value from jsonb_array_elements(lines) loop perform private.pp_stock_entry(org,d.id,site,(l->>'item_id')::uuid,(l->>'quantity')::numeric,g.received_on);end loop;
  if d.id is not null then update public.stock_documents set state='POSTED',document_date=g.received_on,approved_by=auth.uid(),approved_at=clock_timestamp(),completed_by=auth.uid(),completed_at=clock_timestamp(),decision_note=coalesce(nullif(trim(v_note),''),'GRN reviewed and stock posted.') where id=d.id;end if;
  update private.direct_grn_stock_reviews set state='APPROVED' where organisation_id=org and receipt_id=receipt;
 end if;
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(org,case decision when 'APPROVE' then 'DIRECT_GRN_APPROVED_AND_POSTED' else 'DIRECT_GRN_STOCK_REJECTED' end,auth.uid(),receipt,jsonb_build_object('stock_document_id',d.id,'note',v_note));return d.id;
end $$;
revoke all on function private.pp_approve_direct_grn(uuid,uuid,uuid,text,uuid,text,text) from public,anon,authenticated;
alter function public.review_grn_and_post_stock(uuid,uuid,uuid,text,uuid,text,text) rename to pp_approve_po_grn;
alter function public.pp_approve_po_grn(uuid,uuid,uuid,text,uuid,text,text) set schema private;
revoke all on function private.pp_approve_po_grn(uuid,uuid,uuid,text,uuid,text,text) from public,anon,authenticated;
create function public.review_grn_and_post_stock(p_organisation_id uuid,p_receipt_id uuid,p_request_id uuid,p_evidence text,p_site_id uuid,p_decision text,p_note text,p_kind text default 'PO') returns uuid language plpgsql security definer set search_path='' as $$begin
 if p_kind='DIRECT' then return private.pp_approve_direct_grn(p_organisation_id,p_receipt_id,p_request_id,p_evidence,p_site_id,p_decision,p_note);elsif p_kind='PO' then return private.pp_approve_po_grn(p_organisation_id,p_receipt_id,p_request_id,p_evidence,p_site_id,p_decision,p_note);end if;raise exception 'Choose a valid GRN type.' using errcode='22023';
end $$;

create function private.pp_guard_reviewed_grn_stock() returns trigger language plpgsql security definer set search_path='' as $$begin
 if (exists(select 1 from public.stock_documents d where d.organisation_id=new.organisation_id and d.id=new.document_id and d.kind='GRN') or exists(select 1 from private.direct_grn_stock_reviews r where r.organisation_id=new.organisation_id and r.stock_document_id=new.document_id))
 and not(exists(select 1 from private.grn_stock_reviews r where r.organisation_id=new.organisation_id and r.stock_document_id=new.document_id and r.state='POSTING' and r.reviewed_by=auth.uid()) or exists(select 1 from private.direct_grn_stock_reviews r where r.organisation_id=new.organisation_id and r.stock_document_id=new.document_id and r.state='POSTING' and r.reviewed_by=auth.uid())) then raise exception 'Independent GRN approval is required before stock can be added.' using errcode='42501';end if;return new;
end $$;
create trigger reviewed_grn_stock before insert on public.stock_ledger for each row execute function private.pp_guard_reviewed_grn_stock();
revoke all on function private.pp_guard_reviewed_grn_stock() from public,anon,authenticated;

create function public.grn_stock_review_queue(p_organisation_id uuid,p_page integer default 1,p_state text default 'PENDING') returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;begin
 if not private.pp_stock_read(p_organisation_id) or p_page is null or p_page not between 1 and 100000 or p_state not in('ALL','PENDING','APPROVED','REJECTED','LEGACY_POSTED') then raise exception 'Choose an available GRN review queue.' using errcode='42501';end if;
 with rows as materialized(select r.*,g.reference,g.received_on,g.created_label,o.id order_id,o.reference po_reference,o.payload->'header'->>'supplier_name' supplier,o.payload->'header'->>'location_name' outlet from private.grn_stock_reviews r join public.goods_receipts g on g.organisation_id=r.organisation_id and g.id=r.receipt_id join public.purchase_orders o on o.organisation_id=g.organisation_id and o.id=g.order_id where r.organisation_id=p_organisation_id and(p_state='ALL' or r.state=p_state) and not private.pp_receipt_voided(p_organisation_id,g.id) and private.pp_order_read(p_organisation_id,o.id) and private.pp_grn_reviewer(p_organisation_id,o.location_id,r.site_id) and g.created_by<>auth.uid()),paged as(select * from rows order by submitted_at,receipt_id limit 25 offset(p_page-1)*25)
 select jsonb_build_object('total',(select count(*) from rows),'rows',coalesce((select jsonb_agg(jsonb_build_object('id',receipt_id,'order_id',order_id,'reference',reference,'po_reference',po_reference,'date',received_on,'supplier',supplier,'outlet',outlet,'received_by',created_label,'state',state) order by submitted_at,receipt_id) from paged),'[]'::jsonb)) into result;return result;
end $$;
-- Rejected PO receipts release their quantities for a corrected GRN; all source
-- records remain intact. Previously posted receipts cannot be rejected here.
alter function private.pp_receipt_voided(uuid,uuid) rename to pp_receipt_voided_before_stock_review;
create function private.pp_receipt_voided(org uuid,receipt uuid) returns boolean language sql stable security definer set search_path='' as $$select private.pp_receipt_voided_before_stock_review(org,receipt) or exists(select 1 from private.grn_stock_reviews where organisation_id=org and receipt_id=receipt and state='REJECTED');$$;
revoke all on function private.pp_receipt_voided(uuid,uuid),private.pp_receipt_voided_before_stock_review(uuid,uuid) from public,anon,authenticated;

-- Only approved receiving enters the shared purchase-cost stream. Invoice-only
-- history retains its existing independent accounting treatment.
alter function private.pp_received_purchase_costs(uuid,date) rename to pp_received_costs_before_grn_review;
create function private.pp_received_purchase_costs(org uuid,as_of_date date) returns table(event_id uuid,source_kind text,cost_date date,item_id uuid,base_uom_id uuid,currency_code text,base_quantity numeric,net_amount numeric,supplier_id uuid,outlet_id uuid,reference text,receipt_id uuid,receipt_line_id uuid,reconciled_quantity numeric,agreed_unit_cost numeric,recorded_at timestamptz) language sql stable security definer set search_path='' as $$
 select f.* from private.pp_received_costs_before_grn_review(org,as_of_date) f where f.receipt_id is null
 or(f.source_kind like 'DIRECT_GRN%' and exists(select 1 from private.direct_grn_stock_reviews r where r.organisation_id=org and r.receipt_id=f.receipt_id and r.state in('APPROVED','LEGACY_POSTED')))
 or(f.source_kind not like 'DIRECT_GRN%' and exists(select 1 from private.grn_stock_reviews r where r.organisation_id=org and r.receipt_id=f.receipt_id and r.state in('APPROVED','LEGACY_POSTED')));
$$;
revoke all on function private.pp_received_purchase_costs(uuid,date),private.pp_received_costs_before_grn_review(uuid,date) from public,anon,authenticated;

-- Include direct-GRN reviews in the same paginated Finance queue.
drop function public.grn_stock_review_queue(uuid,integer,text);
create function public.grn_stock_review_queue(p_organisation_id uuid,p_page integer default 1,p_state text default 'PENDING') returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;begin
 if not private.pp_stock_read(p_organisation_id) or p_page is null or p_page not between 1 and 100000 or p_state not in('ALL','PENDING','APPROVED','REJECTED','LEGACY_POSTED') then raise exception 'Choose an available GRN review queue.' using errcode='42501';end if;
 with rows as materialized(
 select r.receipt_id id,'PO' kind,r.state,r.submitted_at,g.reference,g.received_on date,g.created_label received_by,o.id order_id,o.reference po_reference,o.payload->'header'->>'supplier_name' supplier,o.payload->'header'->>'location_name' outlet from private.grn_stock_reviews r join public.goods_receipts g on g.organisation_id=r.organisation_id and g.id=r.receipt_id join public.purchase_orders o on o.organisation_id=g.organisation_id and o.id=g.order_id where r.organisation_id=p_organisation_id and(p_state='ALL' or r.state=p_state) and(r.state='REJECTED' or not private.pp_receipt_voided(p_organisation_id,g.id)) and private.pp_order_read(p_organisation_id,o.id) and private.pp_grn_reviewer(p_organisation_id,o.location_id,r.site_id) and g.created_by<>auth.uid()
 union all
 select r.receipt_id,'DIRECT',r.state,r.submitted_at,d.reference,d.received_on,d.submitter_name,null::uuid,null::text,d.payload->'header'->>'supplier_name',d.payload->'header'->>'location_name' from private.direct_grn_stock_reviews r join private.direct_receiving_documents d on d.organisation_id=r.organisation_id and d.id=r.receipt_id where r.organisation_id=p_organisation_id and(p_state='ALL' or r.state=p_state) and private.pp_grn_reviewer(p_organisation_id,d.outlet_id,r.site_id) and r.submitted_by<>auth.uid()
 ),paged as(select * from rows order by submitted_at,id limit 25 offset(p_page-1)*25)
 select jsonb_build_object('total',(select count(*) from rows),'rows',coalesce((select jsonb_agg(to_jsonb(p)-'submitted_at' order by submitted_at,id) from paged p),'[]'::jsonb)) into result;return result;
end $$;
do $$declare sig regprocedure;begin
 for sig in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname in('grn_receiving_centres','grn_stock_review','review_grn_and_post_stock','grn_stock_review_queue','request_stock_document','stock_document_action','confirm_direct_receiving') loop execute format('revoke all on function %s from public,anon',sig);execute format('grant execute on function %s to authenticated',sig);end loop;
end $$;
create trigger active_restaurant_write before insert or update or delete on private.grn_stock_reviews for each row execute function private.pp_require_active_restaurant();
create trigger active_restaurant_write before insert or update or delete on private.direct_grn_stock_reviews for each row execute function private.pp_require_active_restaurant();
-- Pending prices remain inspectable/correctable without entering recipe estimates.
create or replace function public.revise_receiving_prices(p_organisation_id uuid,p_kind text,p_receipt_id uuid,p_request_id uuid,p_revision integer,p_prices jsonb,p_reason text) returns void language plpgsql security definer set search_path='' as $$
declare r jsonb;old private.receiving_price_revisions;digest text:=md5(jsonb_build_array(p_kind,p_receipt_id,p_prices,p_reason)::text);seen uuid[]:='{}';expected integer;begin
 if not private.pp_receiving_price_write(p_organisation_id) then raise exception 'Procurement or Finance must correct receiving prices.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into old from private.receiving_price_revisions where organisation_id=p_organisation_id and request_id=p_request_id;
 if found then if old.input_hash<>digest then raise exception 'Request already used.' using errcode='22023';end if;return;end if;
 if p_kind is null or p_kind not in('PO','DIRECT') or p_request_id is null or length(trim(coalesce(p_reason,''))) not between 1 and 1000 or jsonb_typeof(p_prices) is distinct from 'array' or jsonb_array_length(p_prices) not between 1 and 50 or octet_length(p_prices::text)>16384 then raise exception 'Review receiving prices and enter a correction reason.' using errcode='22023';end if;
 if(p_kind='PO' and not exists(select 1 from public.goods_receipts where organisation_id=p_organisation_id and id=p_receipt_id and not private.pp_receipt_voided(p_organisation_id,id))) or(p_kind='DIRECT' and not exists(select 1 from private.direct_receiving_documents where organisation_id=p_organisation_id and id=p_receipt_id and state='RECEIVED')) then raise exception 'Choose a confirmed GRN in this restaurant.' using errcode='22023';end if;
 select coalesce(max(revision),0) into expected from private.receiving_price_revisions where organisation_id=p_organisation_id and source_kind=p_kind and receipt_id=p_receipt_id;
 if expected is distinct from p_revision then raise exception 'The receiving prices changed. Refresh before correcting.' using errcode='22023';end if;
 for r in select value from jsonb_array_elements(p_prices) loop
  if coalesce(r->>'unit_cost','')!~'^(0|[1-9][0-9]{0,13})(\.[0-9]{1,6})?$' or(r->>'line_id')::uuid=any(seen) or not exists(select 1 from private.pp_received_costs_before_grn_review(p_organisation_id,(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id)) f where f.receipt_id=p_receipt_id and f.receipt_line_id=(r->>'line_id')::uuid) then raise exception 'Enter a valid net cost per base unit for each accepted GRN line.' using errcode='22023';end if;
  seen:=array_append(seen,(r->>'line_id')::uuid);
 end loop;
 -- Store a complete price snapshot so omitted lines retain previous corrections.
 insert into private.receiving_price_revisions(organisation_id,source_kind,receipt_id,request_id,input_hash,revision,prices,reason,created_by)
 select p_organisation_id,p_kind,p_receipt_id,p_request_id,digest,expected+1,jsonb_agg(jsonb_build_object('line_id',f.receipt_line_id,'unit_cost',coalesce((select(v->>'unit_cost')::numeric from jsonb_array_elements(p_prices)v where v->>'line_id'=f.receipt_line_id::text),f.agreed_unit_cost)::text)),trim(p_reason),auth.uid() from private.pp_received_costs_before_grn_review(p_organisation_id,(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id)) f where f.receipt_id=p_receipt_id;
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'GRN_PRICE_CORRECTED',auth.uid(),p_receipt_id,jsonb_build_object('reason',trim(p_reason),'revision',expected+1));
end $$;

create or replace function public.receiving_cost_detail(p_organisation_id uuid,p_receipt_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.pp_reference_price_read(p_organisation_id) then raise exception 'Financial price access required.' using errcode='42501';end if;
 return jsonb_build_object('can_price',private.pp_receiving_price_write(p_organisation_id),'revision',coalesce((select max(revision) from private.receiving_price_revisions where organisation_id=p_organisation_id and receipt_id=p_receipt_id),0),
 'rows',coalesce((select jsonb_agg(to_jsonb(q)) from(select f.receipt_line_id id,i.name,u.code unit,f.currency_code currency,f.base_quantity::text quantity,f.net_amount::text amount,(f.net_amount/f.base_quantity)::text unit_cost,f.agreed_unit_cost::text agreed_unit_cost,f.reconciled_quantity::text reconciled_quantity,f.source_kind from private.pp_received_costs_before_grn_review(p_organisation_id,(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id)) f join public.items i on i.organisation_id=p_organisation_id and i.id=f.item_id join public.units_of_measure u on u.organisation_id=p_organisation_id and u.id=f.base_uom_id where f.receipt_id=p_receipt_id)q),'[]'::jsonb),
 'history',coalesce((select jsonb_agg(jsonb_build_object('revision',revision,'reason',reason,'at',created_at) order by revision desc) from private.receiving_price_revisions where organisation_id=p_organisation_id and receipt_id=p_receipt_id),'[]'::jsonb));
end $$;

-- Status labels are shared across the register, PO detail and GRN review.
create function public.grn_review_states(p_organisation_id uuid,p_receipt_ids uuid[]) returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;begin
 if cardinality(p_receipt_ids)>50 then raise exception 'Use a register page of up to 50 GRNs.' using errcode='22023';end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',r.receipt_id,'state',r.state)),'[]'::jsonb) into result from private.grn_stock_reviews r join public.goods_receipts g on g.organisation_id=r.organisation_id and g.id=r.receipt_id where r.organisation_id=p_organisation_id and r.receipt_id=any(p_receipt_ids) and private.pp_order_read(p_organisation_id,g.order_id);
 return result||coalesce((select jsonb_agg(jsonb_build_object('id',r.receipt_id,'state',r.state)) from private.direct_grn_stock_reviews r where r.organisation_id=p_organisation_id and r.receipt_id=any(p_receipt_ids) and private.pp_direct_receiving_read(p_organisation_id,r.receipt_id)),'[]'::jsonb);
end $$;
revoke all on function public.grn_review_states(uuid,uuid[]) from public,anon;
grant execute on function public.grn_review_states(uuid,uuid[]) to authenticated;
revoke all on function private.pp_receipt_voided(uuid,uuid),private.pp_guard_reviewed_grn_stock() from public,anon,authenticated;
notify pgrst,'reload schema';
commit;
