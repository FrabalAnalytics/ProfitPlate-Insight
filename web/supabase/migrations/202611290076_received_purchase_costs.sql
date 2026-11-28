-- Received quantities establish costs; linked bills reconcile those quantities rather than adding them again.
begin;
create table private.direct_receiving_documents(
 id uuid primary key default gen_random_uuid(),organisation_id uuid not null references public.organisations(id),reference text not null,
 request_id uuid not null,input_hash text not null,revision integer not null default 1,state text not null default 'DRAFT' check(state in('DRAFT','RECEIVED','VOIDED')),
 supplier_id uuid not null,outlet_id uuid not null,document_date date not null,source_reference text not null,payload jsonb not null,
 created_by uuid not null references auth.users(id),price_by uuid not null references auth.users(id),created_at timestamptz not null default now(),
 received_on date,received_at timestamptz,received_by uuid references auth.users(id),submitter_name text,site_id uuid,stock_document_id uuid,notes text not null default '',
 unique(organisation_id,id),unique(organisation_id,request_id),unique(organisation_id,reference),
 foreign key(organisation_id,supplier_id) references public.suppliers(organisation_id,id),foreign key(organisation_id,outlet_id) references public.locations(organisation_id,id),
 foreign key(organisation_id,site_id) references public.stock_locations(organisation_id,id),foreign key(organisation_id,stock_document_id) references public.stock_documents(organisation_id,id)
);
create unique index direct_receiving_source on private.direct_receiving_documents(organisation_id,supplier_id,lower(source_reference)) where state<>'VOIDED';
create table private.direct_receiving_lines(
 id uuid primary key default gen_random_uuid(),organisation_id uuid not null,document_id uuid not null,position integer not null,
 item_id uuid not null,uom_id uuid not null,payload jsonb not null,accepted numeric,rejected numeric,rejection_reason text,
 unique(organisation_id,id),unique(organisation_id,document_id,position),
 foreign key(organisation_id,document_id) references private.direct_receiving_documents(organisation_id,id),foreign key(organisation_id,item_id) references public.items(organisation_id,id),foreign key(organisation_id,uom_id) references public.units_of_measure(organisation_id,id)
);
create table private.receiving_invoice_links(
 organisation_id uuid not null,purchase_id uuid not null,request_id uuid not null,input_hash text not null,version integer not null,
 mappings jsonb not null,created_by uuid not null references auth.users(id),created_at timestamptz not null default now(),
 primary key(organisation_id,purchase_id,version),unique(organisation_id,request_id),foreign key(organisation_id,purchase_id) references public.purchase_headers(organisation_id,id)
);
create table private.receiving_price_revisions(
 organisation_id uuid not null,source_kind text not null check(source_kind in('PO','DIRECT')),receipt_id uuid not null,
 request_id uuid not null,input_hash text not null,revision integer not null,prices jsonb not null,reason text not null,
 created_by uuid not null references auth.users(id),created_at timestamptz not null default now(),
 primary key(organisation_id,source_kind,receipt_id,revision),unique(organisation_id,request_id)
);
revoke all on private.direct_receiving_documents,private.direct_receiving_lines,private.receiving_invoice_links,private.receiving_price_revisions from public,anon,authenticated;
create trigger active_direct_receiving before insert or update or delete on private.direct_receiving_documents for each row execute function private.pp_require_active_restaurant();
create trigger active_direct_receiving_line before insert or update or delete on private.direct_receiving_lines for each row execute function private.pp_require_active_restaurant();
create trigger active_receiving_link before insert on private.receiving_invoice_links for each row execute function private.pp_require_active_restaurant();
create trigger active_receiving_price before insert on private.receiving_price_revisions for each row execute function private.pp_require_active_restaurant();

create function private.pp_receiving_price_write(org uuid) returns boolean language sql stable security definer set search_path='' as $$select private.pp_purchase_write(org) or private.pp_finance(org);$$;
create function private.pp_direct_receiving_read(org uuid,doc uuid) returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from private.direct_receiving_documents d where d.organisation_id=org and d.id=doc and(private.pp_reference_price_read(org) or private.pp_inventory_access(org,d.outlet_id)));
$$;

create function public.save_direct_receiving(p_organisation_id uuid,p_request_id uuid,p_id uuid,p_revision integer,p_document jsonb,p_lines jsonb) returns uuid language plpgsql security definer set search_path='' as $$
declare old private.direct_receiving_documents;prepared jsonb;result uuid;line jsonb;n integer:=0;digest text:=md5(jsonb_build_array(p_document,p_lines)::text);begin
 if not private.pp_receiving_price_write(p_organisation_id) then raise exception 'Procurement or Finance must record agreed receiving prices.' using errcode='42501';end if;
 if p_request_id is null or length(trim(coalesce(p_document->>'reference',''))) not between 1 and 100 then raise exception 'Enter a delivery or market-purchase reference.' using errcode='22023';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into old from private.direct_receiving_documents where organisation_id=p_organisation_id and request_id=p_request_id;
 if found then if old.input_hash<>digest then raise exception 'This request was already used. Refresh before changing it.' using errcode='22023';end if;return old.id;end if;
 prepared:=private.pp_prepare_invoice(p_organisation_id,p_document,p_lines,'DIRECT_RECEIVING');
 if p_id is not null then
  select * into old from private.direct_receiving_documents where organisation_id=p_organisation_id and id=p_id;
  if old.id is null or old.state<>'DRAFT' or old.revision is distinct from p_revision then raise exception 'Receiving details changed or were confirmed. Refresh before editing.' using errcode='22023';end if;
  result:=old.id;delete from private.direct_receiving_lines where organisation_id=p_organisation_id and document_id=result;
  update private.direct_receiving_documents set request_id=p_request_id,input_hash=digest,revision=revision+1,supplier_id=(prepared->'header'->>'supplier_id')::uuid,outlet_id=(prepared->'header'->>'location_id')::uuid,document_date=(prepared->'header'->>'date')::date,source_reference=trim(p_document->>'reference'),payload=prepared,price_by=auth.uid() where organisation_id=p_organisation_id and id=result;
 else
  result:=gen_random_uuid();insert into private.direct_receiving_documents(id,organisation_id,reference,request_id,input_hash,supplier_id,outlet_id,document_date,source_reference,payload,created_by,price_by)
  values(result,p_organisation_id,'DGRN-'||upper(substr(replace(result::text,'-',''),1,12)),p_request_id,digest,(prepared->'header'->>'supplier_id')::uuid,(prepared->'header'->>'location_id')::uuid,(prepared->'header'->>'date')::date,trim(p_document->>'reference'),prepared,auth.uid(),auth.uid());
 end if;
 for line in select value from jsonb_array_elements(prepared->'lines') loop n:=n+1;insert into private.direct_receiving_lines(organisation_id,document_id,position,item_id,uom_id,payload) values(p_organisation_id,result,n,(line->>'item_id')::uuid,(line->>'uom_id')::uuid,line);end loop;
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'DIRECT_RECEIVING_PRICED',auth.uid(),result,jsonb_build_object('reference',p_document->>'reference'));
 return result;
end $$;

create function public.confirm_direct_receiving(p_organisation_id uuid,p_id uuid,p_revision integer,p_date date,p_site_id uuid,p_submitter text,p_lines jsonb,p_confirmed boolean) returns uuid language plpgsql security definer set search_path='' as $$
declare doc private.direct_receiving_documents;line private.direct_receiving_lines;r jsonb;v_accepted numeric;v_rejected numeric;seen uuid[]:='{}';stock_lines jsonb:='[]';stock_id uuid;begin
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into doc from private.direct_receiving_documents where organisation_id=p_organisation_id and id=p_id;
 if doc.id is null or not private.pp_inventory_access(p_organisation_id,doc.outlet_id) or doc.created_by=auth.uid() or doc.price_by=auth.uid() then raise exception 'A different authorised Inventory colleague must confirm this delivery.' using errcode='42501';end if;
 if p_confirmed is distinct from true or length(trim(coalesce(p_submitter,''))) not between 1 and 120 or jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 50 or octet_length(p_lines::text)>65536 then raise exception 'Confirm the delivery, submitter and received quantities.' using errcode='22023';end if;
 if doc.state='RECEIVED' then
  if doc.received_by=auth.uid() and doc.received_on=p_date and doc.site_id=p_site_id and doc.submitter_name=trim(p_submitter)
   and not exists(select 1 from jsonb_array_elements(p_lines) x left join private.direct_receiving_lines l on l.organisation_id=p_organisation_id and l.document_id=p_id and l.id=(x->>'line_id')::uuid where l.id is null or l.accepted is distinct from (x->>'accepted')::numeric or l.rejected is distinct from (x->>'rejected')::numeric or coalesce(l.rejection_reason,'')<>coalesce(x->>'reason',''))
   and jsonb_array_length(p_lines)=(select count(*) from private.direct_receiving_lines where organisation_id=p_organisation_id and document_id=p_id) then return p_id;end if;
  raise exception 'This delivery is already confirmed. Review its existing record.' using errcode='22023';
 end if;
 if doc.state<>'DRAFT' or p_revision is distinct from doc.revision then raise exception 'This receiving record changed. Refresh before confirming.' using errcode='22023';end if;
 if p_date is null or p_date<doc.document_date or p_date>(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id) then raise exception 'Choose a received date from the purchase date through today.' using errcode='22023';end if;
 if not exists(select 1 from public.stock_locations s where s.organisation_id=p_organisation_id and s.id=p_site_id and s.is_active and(s.outlet_id is null or s.outlet_id=doc.outlet_id) and private.pp_stock_site(p_organisation_id,s.id,'request') and private.pp_stock_site(p_organisation_id,s.id,'inventory')) then raise exception 'Choose an assigned receiving stock centre for this outlet.' using errcode='42501';end if;
 for r in select value from jsonb_array_elements(p_lines) loop
  if coalesce(r->>'accepted','')!~'^(0|[1-9][0-9]{0,13})(\.[0-9]{1,6})?$' or coalesce(r->>'rejected','')!~'^(0|[1-9][0-9]{0,13})(\.[0-9]{1,6})?$' then raise exception 'Enter accepted and rejected quantities with up to six decimals.' using errcode='22023';end if;
  select * into line from private.direct_receiving_lines where organisation_id=p_organisation_id and document_id=p_id and id=(r->>'line_id')::uuid;
  if line.id is null or line.id=any(seen) then raise exception 'Review each receiving line once.' using errcode='22023';end if;seen:=array_append(seen,line.id);
  v_accepted:=(r->>'accepted')::numeric;v_rejected:=(r->>'rejected')::numeric;
  if v_accepted+v_rejected>(line.payload->>'quantity')::numeric or(v_rejected>0 and length(trim(coalesce(r->>'reason',''))) not between 1 and 500) then raise exception 'Received quantities exceed the purchase, or rejected goods need a reason.' using errcode='22023';end if;
  update private.direct_receiving_lines set accepted=v_accepted,rejected=v_rejected,rejection_reason=coalesce(r->>'reason','') where organisation_id=p_organisation_id and id=line.id;
  if v_accepted>0 then stock_lines:=stock_lines||jsonb_build_array(jsonb_build_object('item_id',line.item_id,'quantity',round(v_accepted*(line.payload->>'conversion_factor')::numeric,12)::text));end if;
 end loop;
 if cardinality(seen)<>(select count(*) from private.direct_receiving_lines where organisation_id=p_organisation_id and document_id=p_id) or not exists(select 1 from private.direct_receiving_lines where organisation_id=p_organisation_id and document_id=p_id and accepted+rejected>0) then raise exception 'Review all materials and record at least one received or rejected quantity.' using errcode='22023';end if;
 if jsonb_array_length(stock_lines)>0 then
  select jsonb_agg(jsonb_build_object('item_id',item,'quantity',qty::text)) into stock_lines from(select(value->>'item_id')::uuid item,sum((value->>'quantity')::numeric) qty from jsonb_array_elements(stock_lines) group by value->>'item_id') q;
  stock_id:=public.request_stock_document(p_organisation_id,p_id,jsonb_build_object('kind','DIRECT_RECEIPT','destination_id',p_site_id,'date',p_date,'supplier_id',doc.supplier_id,'delivery_reference',doc.source_reference,'note','Direct GRN '||doc.reference),stock_lines);
 end if;
 update private.direct_receiving_documents set state='RECEIVED',revision=revision+1,received_on=p_date,received_at=clock_timestamp(),received_by=auth.uid(),submitter_name=trim(p_submitter),site_id=p_site_id,stock_document_id=stock_id where organisation_id=p_organisation_id and id=p_id;
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'DIRECT_GRN_CONFIRMED',auth.uid(),p_id,jsonb_build_object('stock_document_id',stock_id,'accepted_lines',jsonb_array_length(stock_lines)));
 return p_id;
end $$;

-- All financial comparisons and recipe estimates read this same acquisition stream.
create function private.pp_received_purchase_costs(org uuid,as_of_date date) returns table(
 event_id uuid,source_kind text,cost_date date,item_id uuid,base_uom_id uuid,currency_code text,base_quantity numeric,net_amount numeric,
 supplier_id uuid,outlet_id uuid,reference text,receipt_id uuid,receipt_line_id uuid,reconciled_quantity numeric,agreed_unit_cost numeric,recorded_at timestamptz
) language sql stable security definer set search_path='' as $$
 with current_context as materialized(select distinct on(c.purchase_id) c.* from public.invoice_procurement_contexts c where c.organisation_id=org order by c.purchase_id,c.version desc),
 direct_links as materialized(select distinct on(l.purchase_id) l.* from private.receiving_invoice_links l where l.organisation_id=org order by l.purchase_id,l.version desc),
 invoice_headers as materialized(select h.id,h.created_at,private.pp_current_invoice(org,h.id) value from public.purchase_headers h where h.organisation_id=org),
 invoices as materialized(
  select h.id,h.created_at,n,((h.value->'header')->>'date')::date as cost_day,(h.value->'header'->>'supplier_id')::uuid supplier_id,(h.value->'header'->>'location_id')::uuid outlet_id,h.value->'header'->>'currency' currency,h.value->'header'->>'reference' reference,
   (l->>'item_id')::uuid item_id,coalesce((l->>'base_uom_id')::uuid,i.base_uom_id) base_uom_id,(l->>'base_quantity')::numeric qty,(l->>'net_amount')::numeric amount,
   case when c.route='PO' and p.item_id=(l->>'item_id')::uuid and po.supplier_id=(h.value->'header'->>'supplier_id')::uuid and po.location_id=(h.value->'header'->>'location_id')::uuid then p.id end po_line_id,
   case when coalesce(c.route,'DIRECT')='DIRECT' and dl.item_id=(l->>'item_id')::uuid and dd.supplier_id=(h.value->'header'->>'supplier_id')::uuid and dd.outlet_id=(h.value->'header'->>'location_id')::uuid then dl.id end direct_line_id,c.route
  from invoice_headers h cross join lateral jsonb_array_elements(h.value->'lines') with ordinality x(l,n)
  join public.items i on i.organisation_id=org and i.id=(l->>'item_id')::uuid
  left join current_context c on c.purchase_id=h.id
  left join public.invoice_procurement_lines link on link.organisation_id=org and link.context_id=c.id and link.invoice_line=n
  left join public.purchase_order_lines p on p.organisation_id=org and p.order_id=c.order_id and p.id=link.order_line_id
  left join public.purchase_orders po on po.organisation_id=org and po.id=c.order_id
  left join direct_links d on d.purchase_id=h.id
  left join lateral(select v->>'line_id' line_id from jsonb_array_elements(d.mappings) v where(v->>'invoice_line')::integer=n limit 1) lm on true
  left join private.direct_receiving_lines dl on dl.organisation_id=org and dl.id=lm.line_id::uuid
  left join private.direct_receiving_documents dd on dd.organisation_id=org and dd.id=dl.document_id
  where not coalesce((h.value->>'voided')::boolean,false) and ((h.value->'header')->>'date')::date<=(select(now() at time zone time_zone)::date from public.organisations where id=org)
 ), receipt_prices as materialized(
  select distinct on(r.source_kind,r.receipt_id) r.* from private.receiving_price_revisions r where r.organisation_id=org order by r.source_kind,r.receipt_id,r.revision desc
 ), receipts as materialized(
  select l.id,'GRN' kind,g.received_on cost_day,p.item_id,(p.payload->>'base_uom_id')::uuid base_uom_id,o.payload->'header'->>'currency' currency,
   l.accepted*(p.payload->>'conversion_factor')::numeric qty,
   coalesce((select(v->>'unit_cost')::numeric from jsonb_array_elements(rev.prices) v where v->>'line_id'=l.id::text limit 1),(p.payload->>'net_amount')::numeric/nullif((p.payload->>'base_quantity')::numeric,0)) price,
   o.supplier_id,o.location_id outlet_id,g.reference,g.id receipt_id,l.id receipt_line_id,'PO:'||p.id::text allocation_key,g.created_at
  from public.goods_receipts g join public.goods_receipt_lines l on l.organisation_id=g.organisation_id and l.receipt_id=g.id
  join public.purchase_order_lines p on p.organisation_id=l.organisation_id and p.order_id=l.order_id and p.id=l.order_line_id
  join public.purchase_orders o on o.organisation_id=g.organisation_id and o.id=g.order_id
  left join receipt_prices rev on rev.source_kind='PO' and rev.receipt_id=g.id
  where g.organisation_id=org and l.accepted>0 and not private.pp_receipt_voided(org,g.id)
  union all
  select l.id,'DIRECT_GRN',d.received_on,l.item_id,(l.payload->>'base_uom_id')::uuid,d.payload->'header'->>'currency',l.accepted*(l.payload->>'conversion_factor')::numeric,
   coalesce((select(v->>'unit_cost')::numeric from jsonb_array_elements(rev.prices) v where v->>'line_id'=l.id::text limit 1),(l.payload->>'net_amount')::numeric/nullif((l.payload->>'base_quantity')::numeric,0)),
   d.supplier_id,d.outlet_id,d.reference,d.id,l.id,'DIRECT:'||l.id::text,d.received_at
  from private.direct_receiving_documents d join private.direct_receiving_lines l on l.organisation_id=d.organisation_id and l.document_id=d.id
  left join receipt_prices rev on rev.source_kind='DIRECT' and rev.receipt_id=d.id
  where d.organisation_id=org and d.state='RECEIVED' and l.accepted>0
 ), receipt_intervals as materialized(
  select r.*,sum(qty) over(partition by allocation_key order by cost_day,created_at,id rows unbounded preceding)-qty lo,sum(qty) over(partition by allocation_key order by cost_day,created_at,id rows unbounded preceding) hi from receipts r
 ), invoice_intervals as materialized(
  select i.*,case when po_line_id is not null then 'PO:'||po_line_id::text else 'DIRECT:'||direct_line_id::text end allocation_key,
   sum(qty) over(partition by coalesce(po_line_id,direct_line_id) order by cost_day,created_at,id,n rows unbounded preceding)-qty lo,sum(qty) over(partition by coalesce(po_line_id,direct_line_id) order by cost_day,created_at,id,n rows unbounded preceding) hi
  from invoices i where(po_line_id is not null or direct_line_id is not null) and qty>0
 ), received_costs as(
  select r.id,r.kind,r.cost_day,r.item_id,r.base_uom_id,r.currency,r.qty,r.supplier_id,r.outlet_id,r.reference,r.receipt_id,r.receipt_line_id,r.price,r.created_at,
   coalesce(sum(greatest(0,least(r.hi,i.hi)-greatest(r.lo,i.lo))) filter(where i.id is not null),0) invoiced_qty,
   coalesce(sum(greatest(0,least(r.hi,i.hi)-greatest(r.lo,i.lo))*i.amount/i.qty),0) invoiced_cost
  from receipt_intervals r left join invoice_intervals i on i.allocation_key=r.allocation_key and i.base_uom_id=r.base_uom_id and i.currency=r.currency and i.item_id=r.item_id and i.hi>r.lo and i.lo<r.hi
  where r.cost_day<=as_of_date group by r.id,r.kind,r.cost_day,r.item_id,r.base_uom_id,r.currency,r.qty,r.supplier_id,r.outlet_id,r.reference,r.receipt_id,r.receipt_line_id,r.price,r.created_at
 )
 select id,case when invoiced_qty>0 then kind||'_RECONCILED' else kind end,cost_day,item_id,base_uom_id,currency,qty,invoiced_cost+(qty-invoiced_qty)*price,supplier_id,outlet_id,reference,receipt_id,receipt_line_id,invoiced_qty,price,created_at from received_costs
 union all
 -- Existing invoice-only history remains usable until its receiving link is supplied.
 select i.id,'INVOICE_ONLY',i.cost_day,i.item_id,i.base_uom_id,i.currency,i.qty,i.amount,i.supplier_id,i.outlet_id,i.reference,null::uuid,null::uuid,0::numeric,i.amount/nullif(i.qty,0),i.created_at
 from invoices i where i.cost_day<=as_of_date and i.qty>0 and i.direct_line_id is null
 and not exists(select 1 from direct_links d where d.purchase_id=i.id and jsonb_array_length(d.mappings)>0)
 and(case when i.route='PO' then i.po_line_id is not null and not exists(select 1 from public.goods_receipt_lines r where r.organisation_id=org and r.order_line_id=i.po_line_id) else true end);
$$;
revoke all on function private.pp_receiving_price_write(uuid),private.pp_direct_receiving_read(uuid,uuid),private.pp_received_purchase_costs(uuid,date) from public,anon,authenticated;

create or replace function private.pp_material_months(org uuid,as_of_date date,item uuid default null)
returns table(item_id uuid,cost_month date,id uuid,version integer,price_date date,source_note text,base_uom_id uuid,currency_code text,cost_per_base_unit numeric,base_quantity numeric,total_price numeric,source_count bigint,basis text)
language sql stable security definer set search_path='' as $$
 with facts as materialized(select * from private.pp_received_purchase_costs(org,as_of_date) where item is null or item_id=item),actual as(
  select f.item_id,date_trunc('month',cost_date)::date as month,f.base_uom_id,f.currency_code,sum(f.base_quantity) qty,sum(f.net_amount) amount,count(*) n,max(cost_date) cost_day,
   case when bool_and(source_kind='INVOICE_ONLY') then 'INVOICES' when bool_or(source_kind='INVOICE_ONLY') then 'RECEIPTS_AND_INVOICES' else 'RECEIPTS' end basis
  from facts f group by f.item_id,date_trunc('month',cost_date)::date,f.base_uom_id,f.currency_code
 ), latest_reference as(
  select distinct on(p.item_id,p.price_date) p.* from public.material_reference_prices p where p.organisation_id=org and p.price_date<=as_of_date and(item is null or p.item_id=item) order by p.item_id,p.price_date,p.version desc
 ), reference as(
  select p.item_id,date_trunc('month',p.price_date)::date as month,p.base_uom_id,p.currency_code,sum(p.base_quantity) qty,sum(p.total_price) amount,count(*) n,max(p.price_date) cost_day,(array_agg(p.id order by p.price_date desc,p.version desc))[1] id,(array_agg(p.version order by p.price_date desc,p.version desc))[1] version
  from latest_reference p group by p.item_id,date_trunc('month',p.price_date)::date,p.base_uom_id,p.currency_code
 )
 select a.item_id,a.month,null::uuid,null::integer,a.cost_day,case when a.basis='INVOICES' then 'Unlinked invoice history; match direct GRNs to prevent duplication' else 'Accepted GRN quantities; linked invoices reconcile the same units' end,a.base_uom_id,a.currency_code,a.amount/nullif(a.qty,0),a.qty,a.amount,a.n,a.basis from actual a
 union all
 select r.item_id,r.month,r.id,r.version,r.cost_day,'Initial price fallback; latest entry per material/date',r.base_uom_id,r.currency_code,r.amount/nullif(r.qty,0),r.qty,r.amount,r.n,'REFERENCE_FALLBACK' from reference r where not exists(select 1 from actual a where a.item_id=r.item_id and a.month=r.month);
$$;

create function public.direct_receiving_detail(p_organisation_id uuid,p_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare d private.direct_receiving_documents;begin
 if not private.pp_direct_receiving_read(p_organisation_id,p_id) then raise exception 'Receiving access required.' using errcode='42501';end if;
 select * into d from private.direct_receiving_documents where organisation_id=p_organisation_id and id=p_id;
 return to_jsonb(d)-'input_hash'-'payload'||jsonb_build_object('header',d.payload->'header','can_price',private.pp_receiving_price_write(p_organisation_id),
  'can_receive',d.state='DRAFT' and private.pp_inventory_access(p_organisation_id,d.outlet_id) and d.created_by<>auth.uid() and d.price_by<>auth.uid(),
  'lines',(select jsonb_agg(l.payload||jsonb_build_object('id',l.id,'accepted',l.accepted::text,'rejected',l.rejected::text,'reason',l.rejection_reason) order by l.position) from private.direct_receiving_lines l where l.organisation_id=p_organisation_id and l.document_id=p_id),
  'sites',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) order by s.name) from public.stock_locations s where s.organisation_id=p_organisation_id and s.is_active and(s.outlet_id is null or s.outlet_id=d.outlet_id) and private.pp_stock_site(p_organisation_id,s.id,'request') and private.pp_stock_site(p_organisation_id,s.id,'inventory')),'[]'::jsonb));
end $$;
create function public.direct_receiving_register(p_organisation_id uuid,p_page integer default 1) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not(private.pp_reference_price_read(p_organisation_id) or private.pp_inventory_access(p_organisation_id)) then raise exception 'Receiving access required.' using errcode='42501';end if;
 if p_page is null or p_page not between 1 and 100000 then raise exception 'Choose a valid page.' using errcode='22023';end if;
 return jsonb_build_object('can_price',private.pp_receiving_price_write(p_organisation_id),'total',(select count(*) from private.direct_receiving_documents d where d.organisation_id=p_organisation_id and private.pp_direct_receiving_read(p_organisation_id,d.id)),
  'rows',coalesce((select jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id) from(select d.id,d.reference,d.document_date,d.received_on,d.state,d.created_at,d.payload->'header'->>'supplier_name' supplier,d.payload->'header'->>'location_name' outlet from private.direct_receiving_documents d where d.organisation_id=p_organisation_id and private.pp_direct_receiving_read(p_organisation_id,d.id) order by d.created_at desc,d.id limit 10 offset(p_page-1)*10)q),'[]'::jsonb));
end $$;

-- Matching is explicit for market purchases: a bill cannot be silently counted as a second acquisition.
create function public.link_receiving_invoice(p_organisation_id uuid,p_purchase_id uuid,p_request_id uuid,p_revision integer,p_mappings jsonb) returns void language plpgsql security definer set search_path='' as $$
declare invoice jsonb;r jsonb;l private.direct_receiving_lines;d private.direct_receiving_documents;n integer;seen integer[]:='{}';old private.receiving_invoice_links;digest text:=md5(jsonb_build_array(p_purchase_id,p_revision,p_mappings)::text);begin
 if not private.pp_receiving_price_write(p_organisation_id) then raise exception 'Procurement or Finance access required.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into old from private.receiving_invoice_links where organisation_id=p_organisation_id and request_id=p_request_id;
 if found then if old.input_hash<>digest then raise exception 'Request already used for different links.' using errcode='22023';end if;return;end if;
 invoice:=private.pp_current_invoice(p_organisation_id,p_purchase_id);
 if(invoice->>'revision')::integer is distinct from p_revision or coalesce((invoice->>'voided')::boolean,false) or exists(select 1 from public.invoice_procurement_contexts c where c.organisation_id=p_organisation_id and c.purchase_id=p_purchase_id and c.version=(select max(v.version) from public.invoice_procurement_contexts v where v.organisation_id=p_organisation_id and v.purchase_id=p_purchase_id) and c.route='PO') then raise exception 'Use the current direct-purchase invoice; PO bills reconcile through their PO lines.' using errcode='22023';end if;
 if p_request_id is null or jsonb_typeof(p_mappings) is distinct from 'array' or jsonb_array_length(p_mappings)<>jsonb_array_length(invoice->'lines') or octet_length(p_mappings::text)>16384 then raise exception 'Link every invoice line to its received material.' using errcode='22023';end if;
 for r in select value from jsonb_array_elements(p_mappings) loop
  n:=(r->>'invoice_line')::integer;
  select * into l from private.direct_receiving_lines where organisation_id=p_organisation_id and id=(r->>'line_id')::uuid;
  select * into d from private.direct_receiving_documents where organisation_id=p_organisation_id and id=l.document_id;
  if n is null or n<1 or n>jsonb_array_length(invoice->'lines') or n=any(seen) or l.id is null or d.state<>'RECEIVED' or l.accepted<=0 or (invoice->'lines'->(n-1)->>'item_id')::uuid<>l.item_id or invoice->'header'->>'supplier_id'<>d.supplier_id::text or invoice->'header'->>'location_id'<>d.outlet_id::text or invoice->'header'->>'currency'<>d.payload->'header'->>'currency' then raise exception 'Match each line to accepted stock from the same supplier, outlet, currency and material.' using errcode='22023';end if;
  seen:=array_append(seen,n);
 end loop;
 insert into private.receiving_invoice_links(organisation_id,purchase_id,request_id,input_hash,version,mappings,created_by) values(p_organisation_id,p_purchase_id,p_request_id,digest,coalesce((select max(version) from private.receiving_invoice_links where organisation_id=p_organisation_id and purchase_id=p_purchase_id),0)+1,p_mappings,auth.uid());
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'GRN_INVOICE_RECONCILED',auth.uid(),p_purchase_id,jsonb_build_object('mappings',p_mappings));
end $$;

create function public.receiving_invoice_options(p_organisation_id uuid,p_purchase_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare invoice jsonb;begin
 if not private.pp_receiving_price_write(p_organisation_id) then raise exception 'Procurement or Finance access required.' using errcode='42501';end if;
 invoice:=private.pp_current_invoice(p_organisation_id,p_purchase_id);
 if exists(select 1 from public.invoice_procurement_contexts c where c.organisation_id=p_organisation_id and c.purchase_id=p_purchase_id and c.version=(select max(v.version) from public.invoice_procurement_contexts v where v.organisation_id=p_organisation_id and v.purchase_id=p_purchase_id) and c.route='PO') then return jsonb_build_object('invoice',invoice,'mappings','[]'::jsonb,'lines','[]'::jsonb);end if;
 return jsonb_build_object('invoice',invoice,'mappings',coalesce((select mappings from private.receiving_invoice_links where organisation_id=p_organisation_id and purchase_id=p_purchase_id order by version desc limit 1),'[]'::jsonb),
 'lines',coalesce((select jsonb_agg(jsonb_build_object('id',l.id,'item_id',l.item_id,'reference',d.reference,'date',d.received_on,'name',l.payload->>'item_name','unit',l.payload->>'unit_code','accepted',l.accepted::text) order by d.received_on desc,d.reference,l.position) from private.direct_receiving_lines l join private.direct_receiving_documents d on d.organisation_id=l.organisation_id and d.id=l.document_id where d.organisation_id=p_organisation_id and d.state='RECEIVED' and l.accepted>0 and d.supplier_id=(invoice->'header'->>'supplier_id')::uuid and d.outlet_id=(invoice->'header'->>'location_id')::uuid),'[]'::jsonb));
end $$;

create function public.revise_receiving_prices(p_organisation_id uuid,p_kind text,p_receipt_id uuid,p_request_id uuid,p_revision integer,p_prices jsonb,p_reason text) returns void language plpgsql security definer set search_path='' as $$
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
  if coalesce(r->>'unit_cost','')!~'^(0|[1-9][0-9]{0,13})(\.[0-9]{1,6})?$' or(r->>'line_id')::uuid=any(seen) or not exists(select 1 from private.pp_received_purchase_costs(p_organisation_id,(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id)) f where f.receipt_id=p_receipt_id and f.receipt_line_id=(r->>'line_id')::uuid) then raise exception 'Enter a valid net cost per base unit for each accepted GRN line.' using errcode='22023';end if;
  seen:=array_append(seen,(r->>'line_id')::uuid);
 end loop;
 -- Store a complete price snapshot so omitted lines retain previous corrections.
 insert into private.receiving_price_revisions(organisation_id,source_kind,receipt_id,request_id,input_hash,revision,prices,reason,created_by)
 select p_organisation_id,p_kind,p_receipt_id,p_request_id,digest,expected+1,jsonb_agg(jsonb_build_object('line_id',f.receipt_line_id,'unit_cost',coalesce((select(v->>'unit_cost')::numeric from jsonb_array_elements(p_prices)v where v->>'line_id'=f.receipt_line_id::text),f.agreed_unit_cost)::text)),trim(p_reason),auth.uid() from private.pp_received_purchase_costs(p_organisation_id,(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id)) f where f.receipt_id=p_receipt_id;
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'GRN_PRICE_CORRECTED',auth.uid(),p_receipt_id,jsonb_build_object('reason',trim(p_reason),'revision',expected+1));
end $$;

create function public.receiving_cost_detail(p_organisation_id uuid,p_receipt_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.pp_reference_price_read(p_organisation_id) then raise exception 'Financial price access required.' using errcode='42501';end if;
 return jsonb_build_object('can_price',private.pp_receiving_price_write(p_organisation_id),'revision',coalesce((select max(revision) from private.receiving_price_revisions where organisation_id=p_organisation_id and receipt_id=p_receipt_id),0),
 'rows',coalesce((select jsonb_agg(to_jsonb(q)) from(select f.receipt_line_id id,i.name,u.code unit,f.currency_code currency,f.base_quantity::text quantity,f.net_amount::text amount,(f.net_amount/f.base_quantity)::text unit_cost,f.agreed_unit_cost::text agreed_unit_cost,f.reconciled_quantity::text reconciled_quantity,f.source_kind from private.pp_received_purchase_costs(p_organisation_id,(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id)) f join public.items i on i.organisation_id=p_organisation_id and i.id=f.item_id join public.units_of_measure u on u.organisation_id=p_organisation_id and u.id=f.base_uom_id where f.receipt_id=p_receipt_id)q),'[]'::jsonb),
 'history',coalesce((select jsonb_agg(jsonb_build_object('revision',revision,'reason',reason,'at',created_at) order by revision desc) from private.receiving_price_revisions where organisation_id=p_organisation_id and receipt_id=p_receipt_id),'[]'::jsonb));
end $$;

create function public.purchase_price_analysis(p_organisation_id uuid,p_from date,p_to date,p_outlet_id uuid default null,p_supplier_id uuid default null,p_item_id uuid default null) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;prior_from date;prior_to date;currency text;begin
 if not(private.pp_reference_price_read(p_organisation_id) or private.pp_operations(p_organisation_id,p_outlet_id)) then raise exception 'Financial price analysis access required.' using errcode='42501';end if;
 if p_from is null or p_to is null or p_to<p_from or p_to-p_from>365 or p_to>(select(now() at time zone time_zone)::date from public.organisations where id=p_organisation_id) then raise exception 'Choose a reporting period of up to 366 days through today.' using errcode='22023';end if;
 if(p_outlet_id is not null and not exists(select 1 from public.locations where organisation_id=p_organisation_id and id=p_outlet_id)) or(p_supplier_id is not null and not exists(select 1 from public.suppliers where organisation_id=p_organisation_id and id=p_supplier_id)) or(p_item_id is not null and not exists(select 1 from public.items where organisation_id=p_organisation_id and id=p_item_id)) then raise exception 'Choose filters from this restaurant.' using errcode='42501';end if;
 prior_to:=p_from-1;prior_from:=p_from-(p_to-p_from+1);select currency_code into currency from public.organisations where id=p_organisation_id;
 with facts as materialized(select f.* from private.pp_received_purchase_costs(p_organisation_id,p_to) f where f.cost_date between prior_from and p_to and(p_outlet_id is null or f.outlet_id=p_outlet_id) and(p_supplier_id is null or f.supplier_id=p_supplier_id) and(p_item_id is null or f.item_id=p_item_id) and(private.pp_reference_price_read(p_organisation_id) or private.pp_operations(p_organisation_id,f.outlet_id))),
 grouped as(
  select item_id,base_uom_id,currency_code,case when grouping(supplier_id)=0 then supplier_id end supplier_id,grouping(supplier_id)=1 material,
   sum(base_quantity) filter(where cost_date>=p_from) qty,sum(net_amount) filter(where cost_date>=p_from) amount,
   sum(base_quantity) filter(where cost_date<p_from) prior_qty,sum(net_amount) filter(where cost_date<p_from) prior_amount,
   count(*) filter(where cost_date>=p_from and source_kind='INVOICE_ONLY') invoice_only,
   sum(reconciled_quantity) filter(where cost_date>=p_from) reconciled_quantity
  from facts where currency_code=currency group by grouping sets((item_id,base_uom_id,currency_code),(supplier_id,item_id,base_uom_id,currency_code))
 ), calculated as(
  select g.*,i.name,u.code unit,s.name supplier,amount/qty price,prior_amount/nullif(prior_qty,0) prior_price,
   qty*(amount/qty-prior_amount/nullif(prior_qty,0)) impact,
   (amount/qty/nullif(prior_amount/nullif(prior_qty,0),0)-1)*100 change_percent
  from grouped g join public.items i on i.organisation_id=p_organisation_id and i.id=g.item_id join public.units_of_measure u on u.organisation_id=p_organisation_id and u.id=g.base_uom_id left join public.suppliers s on s.organisation_id=p_organisation_id and s.id=g.supplier_id where qty>0
 ), vendor as(
  select supplier_id,min(supplier) supplier,count(*) material_count,count(*) filter(where prior_price>0) comparable_materials,sum(amount) current_spend,
   sum(impact) filter(where prior_price>0) impact,sum(qty*prior_price) filter(where prior_price>0) baseline_value,
   sum(amount) filter(where prior_price>0) comparable_spend
  from calculated where not material group by supplier_id
 ), monthly as(select date_trunc('month',cost_date)::date as month,item_id,base_uom_id,currency_code,sum(net_amount)/sum(base_quantity) price,sum(base_quantity) quantity from facts where currency_code=currency group by date_trunc('month',cost_date)::date,item_id,base_uom_id,currency_code)
 select jsonb_build_object('from',p_from,'to',p_to,'prior_from',prior_from,'prior_to',prior_to,'currency',currency,'basis','Accepted GRNs at agreed net prices; linked invoices replace the cost of those same units. Unlinked invoice history is included separately.',
 'materials',coalesce((select jsonb_agg(jsonb_build_object('item_id',item_id,'name',name,'unit',unit,'quantity',qty::text,'amount',amount::text,'price',price::text,'prior_price',prior_price::text,'change_percent',change_percent::text,'impact',impact::text,'invoice_only',invoice_only,'reconciled_quantity',reconciled_quantity::text) order by impact desc nulls last,name) from calculated where material),'[]'::jsonb),
 'vendor_materials',coalesce((select jsonb_agg(jsonb_build_object('supplier_id',supplier_id,'supplier',supplier,'item_id',item_id,'name',name,'unit',unit,'quantity',qty::text,'price',price::text,'prior_price',prior_price::text,'change_percent',change_percent::text,'impact',impact::text) order by supplier,name) from calculated where not material),'[]'::jsonb),
 'vendors',coalesce((select jsonb_agg(jsonb_build_object('supplier_id',supplier_id,'supplier',supplier,'material_count',material_count,'comparable_materials',comparable_materials,'current_spend',current_spend::text,'impact',impact::text,'inflation_percent',(impact/nullif(baseline_value,0)*100)::text,'comparable_spend',comparable_spend::text) order by impact desc nulls last,supplier) from vendor),'[]'::jsonb),
 'monthly',coalesce((select jsonb_agg(jsonb_build_object('month',m.month,'item_id',m.item_id,'name',i.name,'unit',u.code,'price',m.price::text,'quantity',m.quantity::text) order by m.month,i.name) from monthly m join public.items i on i.organisation_id=p_organisation_id and i.id=m.item_id join public.units_of_measure u on u.organisation_id=p_organisation_id and u.id=m.base_uom_id),'[]'::jsonb),
 'excluded_currency_lines',(select count(*) from facts where currency_code<>currency),'invoice_only_lines',(select count(*) from facts where source_kind='INVOICE_ONLY' and cost_date>=p_from)) into result;
 return result;
end $$;

-- Extend the existing GRN report so direct receipts are included in filters, detail and exports.
alter function private.pp_purchasing_rows(uuid,text,text,date,date,uuid,uuid,uuid,uuid) rename to pp_purchasing_rows_before_received_costs;
create function private.pp_purchasing_rows(org uuid,report_type text,report_view text,day_from date,day_to date,outlet uuid,supplier uuid,material uuid,actor uuid) returns setof jsonb language plpgsql stable security definer set search_path='' as $$
begin
 return query select * from private.pp_purchasing_rows_before_received_costs(org,report_type,report_view,day_from,day_to,outlet,supplier,material,actor);
 if report_type<>'GRN' then return;end if;
 return query with docs as materialized(select d.* from private.direct_receiving_documents d where d.organisation_id=org and d.state='RECEIVED' and d.received_on between day_from and day_to and private.pp_direct_receiving_read(org,d.id) and(outlet is null or d.outlet_id=outlet) and(supplier is null or d.supplier_id=supplier) and(actor is null or d.received_by=actor) and(material is null or exists(select 1 from private.direct_receiving_lines l where l.organisation_id=org and l.document_id=d.id and l.item_id=material)))
 select jsonb_build_object('id',d.id,'document_id',d.id,'reference',d.reference,'date',d.received_on,'kind','GRN','state','ACTIVE','related_reference','Without PO','outlet',d.payload->'header'->>'location_name','party',d.payload->'header'->>'supplier_name','actor',d.submitter_name,'material_lines',(select count(*) from private.direct_receiving_lines l where l.organisation_id=org and l.document_id=d.id),'delivery_reference',d.source_reference,'materials_search',(select string_agg(l.payload->>'item_name',' ') from private.direct_receiving_lines l where l.organisation_id=org and l.document_id=d.id),'path','/workspace/purchases/receipts/direct','params',jsonb_build_object('id',d.id)) from docs d where report_view='REGISTER'
 union all
 select jsonb_build_object('id',l.id,'document_id',d.id,'reference',d.reference,'date',d.received_on,'kind','GRN','state','ACTIVE','related_reference','Without PO','outlet',d.payload->'header'->>'location_name','party',d.payload->'header'->>'supplier_name','actor',d.submitter_name,'position',l.position,'item',l.payload->>'item_name','item_id',l.item_id,'item_code',i.code,'unit',l.payload->>'unit_code','quantity',l.payload->>'quantity','accepted',l.accepted::text,'rejected',l.rejected::text,'rejection_reason',l.rejection_reason,'delivery_reference',d.source_reference,'path','/workspace/purchases/receipts/direct','params',jsonb_build_object('id',d.id)) from docs d join private.direct_receiving_lines l on l.organisation_id=org and l.document_id=d.id join public.items i on i.organisation_id=org and i.id=l.item_id where report_view='DETAIL' and(material is null or l.item_id=material);
end $$;
alter function public.purchasing_report_options(uuid,text) rename to pp_purchasing_options_before_received_costs;
alter function public.pp_purchasing_options_before_received_costs(uuid,text) set schema private;
create function public.purchasing_report_options(p_organisation_id uuid,p_type text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare base jsonb;begin
 base:=private.pp_purchasing_options_before_received_costs(p_organisation_id,p_type);
 if p_type<>'GRN' then return base;end if;
 return base||jsonb_build_object('suppliers',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) order by s.name) from public.suppliers s where s.organisation_id=p_organisation_id and(exists(select 1 from jsonb_array_elements(base->'suppliers')v where v->>'id'=s.id::text) or exists(select 1 from private.direct_receiving_documents d where d.organisation_id=p_organisation_id and d.supplier_id=s.id and private.pp_direct_receiving_read(p_organisation_id,d.id)))),'[]'::jsonb),
 'materials',coalesce((select jsonb_agg(jsonb_build_object('id',i.id,'name',i.name,'code',i.code) order by i.name) from public.items i where i.organisation_id=p_organisation_id and(exists(select 1 from jsonb_array_elements(base->'materials')v where v->>'id'=i.id::text) or exists(select 1 from private.direct_receiving_lines l where l.organisation_id=p_organisation_id and l.item_id=i.id and private.pp_direct_receiving_read(p_organisation_id,l.document_id)))),'[]'::jsonb),
 'users',coalesce((select jsonb_agg(v order by v->>'name') from(select distinct v from(select value v from jsonb_array_elements(base->'users') union all select jsonb_build_object('id',d.received_by,'name',d.submitter_name) from private.direct_receiving_documents d where d.organisation_id=p_organisation_id and d.state='RECEIVED' and private.pp_direct_receiving_read(p_organisation_id,d.id))q)r),'[]'::jsonb));
end $$;

revoke all on function private.pp_purchasing_options_before_received_costs(uuid,text),private.pp_purchasing_rows_before_received_costs(uuid,text,text,date,date,uuid,uuid,uuid,uuid),private.pp_purchasing_rows(uuid,text,text,date,date,uuid,uuid,uuid,uuid) from public,anon,authenticated;
do $$declare sig regprocedure;begin
 for sig in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname in('save_direct_receiving','confirm_direct_receiving','direct_receiving_detail','direct_receiving_register','link_receiving_invoice','receiving_invoice_options','revise_receiving_prices','receiving_cost_detail','purchase_price_analysis','purchasing_report_options') loop execute format('revoke all on function %s from public,anon',sig);execute format('grant execute on function %s to authenticated',sig);end loop;
end $$;

alter function public.po_last_purchase_price(uuid,uuid,uuid,date) rename to pp_last_price_before_receiving;
alter function public.pp_last_price_before_receiving(uuid,uuid,uuid,date) set schema private;
create function public.po_last_purchase_price(p_organisation_id uuid,p_item_id uuid,p_uom_id uuid,p_as_of date default null) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare fallback jsonb;f record;factor numeric;cutoff date;r public.material_reference_prices;begin
 fallback:=private.pp_last_price_before_receiving(p_organisation_id,p_item_id,p_uom_id,p_as_of);
 if fallback->>'status'='CONVERSION_REQUIRED' then return fallback;end if;
 select least(coalesce(p_as_of,(now() at time zone time_zone)::date),(now() at time zone time_zone)::date) into cutoff from public.organisations where id=p_organisation_id;
 select c.*,s.name supplier from private.pp_received_purchase_costs(p_organisation_id,cutoff)c join public.suppliers s on s.organisation_id=p_organisation_id and s.id=c.supplier_id where c.item_id=p_item_id order by c.cost_date desc,c.recorded_at desc,c.event_id desc limit 1 into f;
 if f.event_id is null then
  if fallback->>'source'='INITIAL_PRICE' then return fallback;end if;
  select * into r from public.material_reference_prices x where x.organisation_id=p_organisation_id and x.item_id=p_item_id and x.price_date<=cutoff order by x.price_date desc,x.version desc limit 1;
  if not found then return jsonb_build_object('status','NOT_FOUND','unit_code',fallback->>'unit_code');end if;
  select case when u.dimension='PACKAGE' then(select c.factor from public.item_uom_conversions c where c.organisation_id=p_organisation_id and c.item_id=p_item_id and c.from_uom_id=p_uom_id and c.effective_from<=cutoff order by c.effective_from desc limit 1) else u.canonical_factor/b.canonical_factor end into factor from public.units_of_measure u join public.units_of_measure b on b.organisation_id=u.organisation_id and b.id=r.base_uom_id where u.organisation_id=p_organisation_id and u.id=p_uom_id;
  return jsonb_build_object('status','FOUND','source','INITIAL_PRICE','unit_price',(r.cost_per_base_unit*factor)::text,'unit_code',fallback->>'unit_code','currency',r.currency_code,'date',r.price_date,'price_basis','REFERENCE');
 end if;
 select case when u.dimension='PACKAGE' then(select c.factor from public.item_uom_conversions c where c.organisation_id=p_organisation_id and c.item_id=p_item_id and c.from_uom_id=p_uom_id and c.effective_from<=cutoff order by c.effective_from desc limit 1) else u.canonical_factor/b.canonical_factor end into factor from public.units_of_measure u join public.units_of_measure b on b.organisation_id=u.organisation_id and b.id=f.base_uom_id where u.organisation_id=p_organisation_id and u.id=p_uom_id;
 return jsonb_build_object('status','FOUND','source',case when f.source_kind='INVOICE_ONLY' then 'INVOICE' else 'GRN' end,'net_basis',true,'unit_price',(f.net_amount/f.base_quantity*factor)::text,'unit_code',(select code from public.units_of_measure where organisation_id=p_organisation_id and id=p_uom_id),'currency',f.currency_code,'date',f.cost_date,'supplier',f.supplier,'reference',f.reference,'price_basis','EXCLUSIVE');
end $$;
revoke all on function private.pp_last_price_before_receiving(uuid,uuid,uuid,date) from public,anon,authenticated;
revoke all on function public.po_last_purchase_price(uuid,uuid,uuid,date) from public,anon;
grant execute on function public.po_last_purchase_price(uuid,uuid,uuid,date) to authenticated;

-- Preserve all existing briefing sections and saved reviews; replace only the live price comparison.
alter function public.executive_profitability_briefing(uuid,date,date,uuid) rename to pp_briefing_before_receiving;
alter function public.pp_briefing_before_receiving(uuid,date,date,uuid) set schema private;
create function public.executive_profitability_briefing(p_organisation_id uuid,p_from date,p_to date,p_location_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare packet jsonb;prices jsonb;prior_from date;currency text;begin
 packet:=private.pp_briefing_before_receiving(p_organisation_id,p_from,p_to,p_location_id);
 prior_from:=p_from-(p_to-p_from+1);currency:=packet->'summary'->>'currency_code';
 with facts as materialized(select f.* from private.pp_received_purchase_costs(p_organisation_id,p_to) f where f.cost_date between prior_from and p_to and(p_location_id is null or f.outlet_id=p_location_id)),
 grouped as(select item_id,base_uom_id,outlet_id,sum(net_amount) filter(where cost_date>=p_from) amount,sum(base_quantity) filter(where cost_date>=p_from) qty,sum(net_amount) filter(where cost_date<p_from) prior_amount,sum(base_quantity) filter(where cost_date<p_from) prior_qty from facts where currency_code=currency group by item_id,base_uom_id,outlet_id),
 calculated as(select g.*,amount/qty current_price,prior_amount/nullif(prior_qty,0) prior_price,qty*(amount/qty-prior_amount/nullif(prior_qty,0)) impact from grouped g where qty>0),
 rising as(select c.item_id,i.name,c.outlet_id outlet,l.name outlet_name,u.code unit,c.current_price::text,c.prior_price::text,c.impact::text,((c.current_price/nullif(c.prior_price,0)-1)*100)::text change_percent from calculated c join public.items i on i.organisation_id=p_organisation_id and i.id=c.item_id join public.locations l on l.organisation_id=p_organisation_id and l.id=c.outlet_id join public.units_of_measure u on u.organisation_id=p_organisation_id and u.id=c.base_uom_id where c.impact>0 and c.prior_price>0)
 select jsonb_build_object('unavailable',null,'total',(select count(*) from rising),'impact',coalesce((select sum(impact::numeric) from rising),0)::text,'rows',coalesce((select jsonb_agg(to_jsonb(q)) from(select * from rising order by impact::numeric desc,name limit 5)q),'[]'::jsonb),'unmatched',(select count(*) from calculated where prior_qty is null or prior_price<=0),'excluded_currency_invoices',(select count(*) from facts where currency_code<>currency),'basis','RECEIVED_COSTS') into prices;
 return packet||jsonb_build_object('prices',prices);
end $$;
revoke all on function private.pp_briefing_before_receiving(uuid,date,date,uuid) from public,anon,authenticated;
revoke all on function public.executive_profitability_briefing(uuid,date,date,uuid) from public,anon;
grant execute on function public.executive_profitability_briefing(uuid,date,date,uuid) to authenticated;
create trigger receiving_link_immutable before update or delete on private.receiving_invoice_links for each row execute function private.pp_procurement_immutable();
create trigger receiving_price_immutable before update or delete on private.receiving_price_revisions for each row execute function private.pp_procurement_immutable();
notify pgrst,'reload schema';
commit;
