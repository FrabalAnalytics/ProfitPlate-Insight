-- Preserve the existing no-approval stock workflow; add a reason per material.
begin;
create function public.record_material_waste(p_organisation_id uuid,p_request_id uuid,p_document jsonb,p_lines jsonb) returns uuid
language plpgsql security definer set search_path='' as $$
declare line jsonb;doc uuid;code text;label text;note text;reasons jsonb:='{}'::jsonb;clean jsonb:='[]'::jsonb;document jsonb;common_code text;begin
 if p_document->>'kind' is distinct from 'WASTE' or jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 100 or octet_length(p_lines::text)>65536 then
  raise exception 'Enter 1 to 100 waste materials with their quantities and reasons.' using errcode='22023';end if;
 for line in select value from jsonb_array_elements(p_lines) loop
  code:=line->>'reason_code';note:=trim(coalesce(line->>'reason_note',''));
  label:=case code when 'SPOILAGE' then 'Spoilage' when 'EXPIRY' then 'Expiry' when 'DAMAGE' then 'Damage' when 'BAD_PRODUCTION' then 'Bad production' when 'OTHER' then 'Other loss' end;
  if label is null or length(note)>500 or nullif(line->>'item_id','') is null then raise exception 'Choose a waste reason for every material and keep each note within 500 characters.' using errcode='22023';end if;
  if reasons ? (line->>'item_id') then raise exception 'Select each material once per waste record.' using errcode='22023';end if;
  reasons:=reasons||jsonb_build_object(line->>'item_id',jsonb_build_object('reason_code',code,'reason_note',note,'reason',label||case when note<>'' then ': '||note else '' end));
  clean:=clean||jsonb_build_array(jsonb_build_object('item_id',line->>'item_id','quantity',line->>'quantity','reason_code',code,'reason_note',note));
 end loop;
 select min(value->>'reason_code') into common_code from jsonb_array_elements(clean) having count(distinct value->>'reason_code')=1;
 document:=(p_document-'waste_reason_code')||jsonb_build_object('note',coalesce(nullif(trim(p_document->>'note'),''),'Material waste recorded'));
 if common_code is not null then document:=document||jsonb_build_object('waste_reason_code',common_code);end if;
 -- Existing posting retains centre ownership, named submitters, replay protection and atomic stock updates.
 doc:=public.request_stock_document(p_organisation_id,p_request_id,document,clean);
 update public.stock_documents d set lines=(select jsonb_agg(l||(reasons->(l->>'item_id')) order by n) from jsonb_array_elements(d.lines)with ordinality rows(l,n))
 where d.organisation_id=p_organisation_id and d.id=doc;
 return doc;
end $$;
revoke all on function public.record_material_waste(uuid,uuid,jsonb,jsonb) from public,anon;
grant execute on function public.record_material_waste(uuid,uuid,jsonb,jsonb) to authenticated;

-- Existing records retain their document-level reason. New records use their line reason everywhere.
do $$declare signature text;definition text;updated text;begin
 foreach signature in array array['private.pp_processing_activity_before_direct(uuid,uuid,date,date,text,integer,text)','public.centre_waste_report(uuid,uuid,date,date,text,integer,text,boolean)'] loop
  select pg_get_functiondef(signature::regprocedure) into definition;
  updated:=replace(definition,$old$l->>'quantity',d.note,false$old$,$new$l->>'quantity',coalesce(nullif(l->>'reason',''),d.note),false$new$);
  if updated=definition then raise exception 'Waste report foundation differs: %',signature;end if;execute updated;
 end loop;
 foreach signature in array array['public.waste_analysis(uuid,uuid,date,date)','private.pp_review_operating(uuid,date,date,uuid,uuid)'] loop
  select pg_get_functiondef(signature::regprocedure) into definition;
  updated:=replace(definition,$old$coalesce(d.waste_reason_code,'UNCLASSIFIED')$old$,$new$coalesce((select l->>'reason_code' from jsonb_array_elements(d.lines)l where l->>'item_id'=v.item_id::text),d.waste_reason_code,'UNCLASSIFIED')$new$);
  if updated=definition then raise exception 'Waste analysis foundation differs: %',signature;end if;execute updated;
 end loop;
end $$;
notify pgrst,'reload schema';
commit;
