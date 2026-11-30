-- Reviewed Finance / Restaurant Administrator changes to unreceived PO lines.
begin;
create table private.po_amendments(
 organisation_id uuid not null,order_id uuid not null,request_id uuid not null,actor_id uuid not null references auth.users(id),
 actor_label text not null,digest text not null,reason text not null,before_value jsonb not null,after_value jsonb not null,
 created_at timestamptz not null default clock_timestamp(),primary key(organisation_id,request_id),
 foreign key(organisation_id,order_id) references public.purchase_orders(organisation_id,id)
);
create table private.po_amendment_context(transaction_id bigint not null,organisation_id uuid not null,order_id uuid not null,actor_id uuid not null,primary key(transaction_id,organisation_id,order_id));
revoke all on private.po_amendments,private.po_amendment_context from public,anon,authenticated;
create trigger active_restaurant_write before insert or update or delete on private.po_amendments for each row execute function private.pp_require_active_restaurant();
create function private.pp_can_amend_po(org uuid,po uuid) returns boolean language sql stable security definer set search_path='' as $$
 select private.pp_order_read(org,po) and exists(select 1 from public.purchase_orders o where o.organisation_id=org and o.id=po and o.status='ISSUED'
 and(private.pp_stock_role(org,'restaurant_admin',null) or private.pp_stock_role(org,'finance',o.location_id)));
$$;
revoke all on function private.pp_can_amend_po(uuid,uuid) from public,anon,authenticated;
create function private.pp_po_line_committed(org uuid,line uuid) returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.goods_receipt_lines where organisation_id=org and order_line_id=line)
 or exists(select 1 from public.invoice_procurement_lines where organisation_id=org and order_line_id=line);
$$;
revoke all on function private.pp_po_line_committed(uuid,uuid) from public,anon,authenticated;
-- Keep issued documents protected outside the explicit, audited amendment transaction.
create or replace function private.pp_order_protect() returns trigger language plpgsql security definer set search_path='' as $$
declare org uuid;po uuid;issued boolean;begin
 if tg_table_name='purchase_orders' then org:=old.organisation_id;po:=old.id;issued:=old.status='ISSUED';
 else org:=coalesce(new.organisation_id,old.organisation_id);po:=coalesce(new.order_id,old.order_id);
 issued:=exists(select 1 from public.purchase_orders where organisation_id=org and id=po and status='ISSUED');end if;
 if issued then
  if tg_op<>'UPDATE' or not private.pp_can_amend_po(org,po) or not exists(select 1 from private.po_amendment_context c where c.transaction_id=txid_current() and c.organisation_id=org and c.order_id=po and c.actor_id=auth.uid()) then
   raise exception 'Issued orders can only be changed through a reviewed Finance or Administrator amendment.' using errcode='42501';end if;
  if tg_table_name='purchase_orders' then
   if (to_jsonb(new)-array['payload','input_lines','revision']) is distinct from (to_jsonb(old)-array['payload','input_lines','revision']) then raise exception 'Only line quantities and quoted prices can be amended.' using errcode='42501';end if;
  else
   if (to_jsonb(new)-array['payload','quantity']) is distinct from (to_jsonb(old)-array['payload','quantity']) or private.pp_po_line_committed(org,old.id) then raise exception 'Received or invoiced PO lines cannot be rewritten.' using errcode='42501';end if;
  end if;
 elsif tg_table_name='purchase_orders' and tg_op='DELETE' then raise exception 'Orders cannot be deleted.' using errcode='42501';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;

alter function public.purchase_order_access(uuid,uuid) rename to pp_po_access_before_amendments;
alter function public.pp_po_access_before_amendments(uuid,uuid) set schema private;
revoke all on function private.pp_po_access_before_amendments(uuid,uuid) from public,anon,authenticated;
create function public.purchase_order_access(p_organisation_id uuid,p_order_id uuid default null) returns jsonb language sql stable security definer set search_path='' as $$
 select private.pp_po_access_before_amendments(p_organisation_id,p_order_id)||jsonb_build_object('amend',coalesce(private.pp_can_amend_po(p_organisation_id,p_order_id),false));
$$;
alter function public.get_purchase_order(uuid,uuid) rename to pp_get_po_before_amendments;
alter function public.pp_get_po_before_amendments(uuid,uuid) set schema private;
revoke all on function private.pp_get_po_before_amendments(uuid,uuid) from public,anon,authenticated;
create function public.get_purchase_order(p_organisation_id uuid,p_order_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;begin
 result:=private.pp_get_po_before_amendments(p_organisation_id,p_order_id);
 return result||jsonb_build_object('locked_lines',coalesce((select jsonb_agg(id) from public.purchase_order_lines where organisation_id=p_organisation_id and order_id=p_order_id and private.pp_po_line_committed(p_organisation_id,id)),'[]'::jsonb),
 'amendments',coalesce((select jsonb_agg(jsonb_build_object('reason',reason,'actor',actor_label,'created_at',created_at,'before',before_value,'after',after_value) order by created_at desc) from private.po_amendments where organisation_id=p_organisation_id and order_id=p_order_id),'[]'::jsonb));
end $$;
create function public.amend_issued_purchase_order(p_organisation_id uuid,p_order_id uuid,p_request_id uuid,p_revision integer,p_lines jsonb,p_reason text,p_evidence text default null,p_apply boolean default false) returns jsonb
language plpgsql security definer set search_path='' as $$
declare po public.purchase_orders;ordered public.purchase_order_lines;entry jsonb;clean jsonb:='[]'::jsonb;prepared jsonb;original jsonb;digest text;prior private.po_amendments;total numeric:=0;amount numeric;basis text;proposed jsonb;changed boolean:=false;seen uuid[]:='{}';evidence text;label text;begin
 if not private.pp_can_amend_po(p_organisation_id,p_order_id) then raise exception 'Finance or Restaurant Administrator access is required for this PO.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id and access_state='ACTIVE' for update;
 if not found then raise exception 'An active restaurant is required.' using errcode='42501';end if;
 if p_request_id is null or p_apply is null or jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 50 or octet_length(p_lines::text)>65536 or length(trim(coalesce(p_reason,''))) not between 5 and 1000 then raise exception 'Review the existing PO lines and explain the amendment (5 to 1000 characters).' using errcode='22023';end if;
 digest:=md5(jsonb_build_array(p_order_id,p_revision,p_lines,trim(p_reason))::text);
 select * into prior from private.po_amendments where organisation_id=p_organisation_id and request_id=p_request_id;
 if found then if prior.actor_id<>auth.uid() or prior.digest<>digest then raise exception 'Refresh before changing an applied amendment.' using errcode='22023';end if;return jsonb_build_object('applied',true,'order_id',p_order_id);end if;
 select * into po from public.purchase_orders where organisation_id=p_organisation_id and id=p_order_id for update;
 if po.revision is distinct from p_revision then raise exception 'This PO changed. Refresh and review the latest revision.' using errcode='22023';end if;
 if jsonb_array_length(p_lines)<>(select count(*) from public.purchase_order_lines where organisation_id=p_organisation_id and order_id=p_order_id) then raise exception 'Keep all existing material lines. Adding or removing materials requires a separate PO.' using errcode='22023';end if;
 basis:=po.payload->'header'->>'price_basis';
 original:=jsonb_build_object('revision',po.revision,'header',po.payload->'header','lines',(select jsonb_agg(x.payload||jsonb_build_object('id',x.id) order by position) from public.purchase_order_lines x where organisation_id=p_organisation_id and order_id=p_order_id));
 for ordered in select * from public.purchase_order_lines where organisation_id=p_organisation_id and order_id=p_order_id order by position for update loop
  if (select count(*) from jsonb_array_elements(p_lines)e where e->>'id'=ordered.id::text)<>1 then raise exception 'Keep each original PO line exactly once.' using errcode='22023';end if;
  select value into entry from jsonb_array_elements(p_lines) where value->>'id'=ordered.id::text;
  if exists(select 1 from unnest(array['quantity','unit_price','discount','tax'])k where coalesce(entry->>k,'')!~'^(0|[1-9][0-9]{0,13})(\.[0-9]{1,6})?$') then raise exception 'Enter valid quantities and prices without commas (up to six decimal places).' using errcode='22023';end if;
  if (entry->>'quantity')::numeric<=0 or (entry->>'unit_price')::numeric<=0 then raise exception 'Quantity and unit price must be positive.' using errcode='22023';end if;
  if (entry->>'quantity')::numeric<>ordered.quantity or (entry->>'unit_price')::numeric<>(ordered.payload->>'unit_price')::numeric or (entry->>'discount')::numeric<>(ordered.payload->>'line_discount')::numeric or (entry->>'tax')::numeric<>(ordered.payload->>'tax')::numeric then
   if private.pp_po_line_committed(p_organisation_id,ordered.id) then raise exception 'This material already has receiving or invoice records. Its PO terms are protected; use the receiving-price correction workflow or a separate PO.' using errcode='22023';end if;
   changed:=true;
  end if;
  amount:=(entry->>'quantity')::numeric*(entry->>'unit_price')::numeric-(entry->>'discount')::numeric;
  total:=total+amount+case when basis='EXCLUSIVE' then (entry->>'tax')::numeric else 0 end;
  clean:=clean||jsonb_build_array(entry-'id'||jsonb_build_object('item_id',ordered.item_id,'uom_id',ordered.uom_id));seen:=array_append(seen,ordered.id);
 end loop;
 if not changed then raise exception 'Change a quantity or quoted price before reviewing an amendment.' using errcode='22023';end if;
 prepared:=private.pp_prepare_invoice(p_organisation_id,po.input_document||jsonb_build_object('reference',po.reference,'total',total::text),clean,'ORDER_'||po.id::text);
 proposed:=jsonb_build_object('revision',po.revision+1,'header',prepared->'header','lines',
 (select jsonb_agg((case when (v->>'quantity')::numeric=l.quantity and (v->>'unit_price')::numeric=(l.payload->>'unit_price')::numeric
 and (v->>'line_discount')::numeric=(l.payload->>'line_discount')::numeric and (v->>'tax')::numeric=(l.payload->>'tax')::numeric then l.payload
 else v||jsonb_build_object('conversion_factor',l.payload->>'conversion_factor','base_quantity',((v->>'quantity')::numeric*(l.payload->>'conversion_factor')::numeric)::text) end)||jsonb_build_object('id',l.id) order by n)
 from jsonb_array_elements(prepared->'lines') with ordinality rows(v,n) join public.purchase_order_lines l on l.organisation_id=p_organisation_id and l.order_id=p_order_id and l.id=seen[n::integer]));
 evidence:=md5(jsonb_build_array(digest,original,proposed,(select coalesce(jsonb_agg(id order by id),'[]'::jsonb) from public.purchase_order_lines where organisation_id=p_organisation_id and order_id=p_order_id and private.pp_po_line_committed(p_organisation_id,id)))::text);
 if not p_apply then return jsonb_build_object('applied',false,'before',original,'after',proposed,'evidence',evidence);end if;
 if p_evidence is distinct from evidence then raise exception 'The PO or receiving records changed. Review the amendment again.' using errcode='22023';end if;
 insert into private.po_amendment_context values(txid_current(),p_organisation_id,p_order_id,auth.uid());
 for entry in select value from jsonb_array_elements(proposed->'lines') loop
  update public.purchase_order_lines set quantity=(entry->>'quantity')::numeric,payload=entry-'id'
  where organisation_id=p_organisation_id and order_id=p_order_id and id=(entry->>'id')::uuid
  and payload is distinct from entry-'id';
 end loop;
 update public.purchase_orders set input_lines=clean,payload=prepared-'csv'-'report',revision=revision+1 where organisation_id=p_organisation_id and id=p_order_id;
 update private.po_price_baselines b set quote_unit_cost=(l.payload->>'net_amount')::numeric/nullif((l.payload->>'base_quantity')::numeric,0),base_quantity=(l.payload->>'base_quantity')::numeric
 from public.purchase_order_lines l where l.organisation_id=p_organisation_id and l.order_id=p_order_id and b.organisation_id=l.organisation_id and b.line_id=l.id;
 delete from private.po_amendment_context where transaction_id=txid_current() and organisation_id=p_organisation_id and order_id=p_order_id;
 select coalesce(email,auth.uid()::text) into label from auth.users where id=auth.uid();
 insert into private.po_amendments values(p_organisation_id,p_order_id,p_request_id,auth.uid(),label,digest,trim(p_reason),original,proposed,clock_timestamp());
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'ISSUED_PO_AMENDED',auth.uid(),p_order_id,jsonb_build_object('reason',trim(p_reason),'before',original,'after',proposed,'stock_changed',false));
 return jsonb_build_object('applied',true,'order_id',p_order_id);
end $$;
revoke all on function public.purchase_order_access(uuid,uuid),public.get_purchase_order(uuid,uuid),public.amend_issued_purchase_order(uuid,uuid,uuid,integer,jsonb,text,text,boolean) from public,anon;
grant execute on function public.purchase_order_access(uuid,uuid),public.get_purchase_order(uuid,uuid),public.amend_issued_purchase_order(uuid,uuid,uuid,integer,jsonb,text,text,boolean) to authenticated;
notify pgrst,'reload schema';
commit;
