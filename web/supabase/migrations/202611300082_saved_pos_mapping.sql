-- Saved POS formats and translations reuse reviewed sales and stock controls.
begin;
create table private.pos_sales_profiles(
 id uuid primary key default gen_random_uuid(),organisation_id uuid not null references public.organisations(id),
 name text not null,source_system text not null,revision integer not null default 1,is_active boolean not null default true,
 config jsonb not null,created_by uuid not null references auth.users(id),created_at timestamptz not null default now(),updated_at timestamptz not null default now(),
 unique(organisation_id,id),unique(organisation_id,source_system)
);
create table private.pos_sales_sources(
 organisation_id uuid not null,batch_id uuid not null,profile_id uuid not null,profile_revision integer not null,
 raw_csv text not null,filename text not null,raw_hash text not null,profile_snapshot jsonb not null,
 primary key(organisation_id,batch_id),
 foreign key(organisation_id,batch_id) references public.sales_import_batches(organisation_id,id),
 foreign key(organisation_id,profile_id) references private.pos_sales_profiles(organisation_id,id)
);
alter table private.pos_sales_profiles enable row level security;
alter table private.pos_sales_sources enable row level security;
revoke all on private.pos_sales_profiles,private.pos_sales_sources from public,anon,authenticated;
create trigger active_restaurant_write before insert or update or delete on private.pos_sales_profiles for each row execute function private.pp_require_active_restaurant();
create trigger active_restaurant_write before insert or update or delete on private.pos_sales_sources for each row execute function private.pp_require_active_restaurant();
create function private.pp_pos_csv(p_csv text,p_delimiter text)
returns jsonb language plpgsql immutable set search_path='' as $$
declare headers text[]:=array['Organisation_Code','Source_System','Location_Code','Sale_Date','Transaction_Ref','Line_Ref','Menu_Code','Quantity','Gross_Sales','Discount','Tax','Net_Sales','Channel_Code','Line_Type','Parent_Line_Ref','Status'];
 text_input text:=p_csv; cell text:=''; cells text[]:='{}'; quoted boolean:=false; closed boolean:=false;
 i integer:=1; ch text; row_number integer:=0; result jsonb:='[]'; obj jsonb; k integer;
begin
 if p_delimiter is null or p_delimiter not in(',', ';', chr(9)) then raise exception 'Choose comma, semicolon or tab-separated CSV.' using errcode='22023';end if;
 if p_csv is null or octet_length(p_csv)>131072 then raise exception 'Use a UTF-8 CSV under 128 KB.' using errcode='22023'; end if;
 if left(text_input,1)=chr(65279) then text_input:=substr(text_input,2); end if;
 text_input:=text_input||chr(10);
 while i<=length(text_input) loop
  ch:=substr(text_input,i,1);
  if quoted then
   if ch='"' and substr(text_input,i+1,1)='"' then cell:=cell||'"'; i:=i+1;
   elsif ch='"' then quoted:=false; closed:=true; else cell:=cell||ch; end if;
  elsif ch=p_delimiter or ch=chr(10) or ch=chr(13) then
   cells:=array_append(cells,trim(cell)); cell:=''; closed:=false;
   if ch<>p_delimiter then
    if ch=chr(13) and substr(text_input,i+1,1)=chr(10) then i:=i+1; end if;
    if exists(select 1 from unnest(cells) v where v<>'') then
     row_number:=row_number+1;
     if row_number=1 then
      headers:=cells;
      if cardinality(headers)>40 or exists(select 1 from unnest(headers) h where length(h) not between 1 and 100) or cardinality(headers)<>(select count(distinct h) from unnest(headers)h) then raise exception 'Use unique, non-empty column headings (up to 40 columns).' using errcode='22023';end if;
     else
      if row_number>101 then raise exception 'Import at most 100 sales rows at a time.' using errcode='22023'; end if;
      if cardinality(cells)<>cardinality(headers) then raise exception 'Data row %: column count differs from the header. Quote values containing delimiters.',row_number-1 using errcode='22023'; end if;
      obj:='{}'; for k in 1..cardinality(headers) loop obj:=obj||jsonb_build_object(headers[k],cells[k]); end loop;
      result:=result||jsonb_build_array(obj);
     end if;
    end if;
    cells:='{}';
   end if;
  elsif ch='"' then
   if cell<>'' or closed then raise exception 'A CSV quote is misplaced.' using errcode='22023'; end if; quoted:=true;
  else
   if closed then raise exception 'Unexpected text after a quoted CSV value.' using errcode='22023'; end if; cell:=cell||ch;
  end if;
  i:=i+1;
 end loop;
 if quoted then raise exception 'The CSV contains an unclosed quote.' using errcode='22023'; end if;
 if jsonb_array_length(result)=0 then raise exception 'Include the header and at least one data row.' using errcode='22023'; end if;
 return jsonb_build_object('headers',to_jsonb(headers),'rows',result);
end; $$;

revoke all on function private.pp_pos_csv(text,text) from public,anon,authenticated;

create function private.pp_pos_config(org uuid,c jsonb) returns void language plpgsql security definer set search_path='' as $$declare key text;v text;field text;begin
 if jsonb_typeof(c) is distinct from 'object' or octet_length(c::text)>32768 or coalesce(length(trim(c->>'source_org')),0) not between 1 and 40
 or coalesce(c->>'basis','') not in('EXCLUSIVE','INCLUSIVE','GROSS_INCLUSIVE') or coalesce(c->>'date_format','') not in('ISO','DMY','MDY')
 or coalesce(c->>'delimiter','') not in(',', ';',chr(9)) or coalesce(c->>'number_format','') not in('PLAIN','GROUPED')
 or jsonb_typeof(c->'columns') is distinct from 'object' or jsonb_typeof(c->'defaults') is distinct from 'object' or jsonb_typeof(c->'locations') is distinct from 'object' or jsonb_typeof(c->'channels') is distinct from 'object'
 then raise exception 'Complete the POS source, tax format and file mappings.' using errcode='22023';end if;
 for key,v in select * from jsonb_each_text(c->'columns') loop
  if key not in('Location_Code','Sale_Date','Transaction_Ref','Line_Ref','Menu_Name','Quantity','Gross_Sales','Discount','Tax','Net_Sales','Channel_Code','Line_Type','Parent_Line_Ref','Status') or length(v)>100 then raise exception 'Choose supported sales columns.' using errcode='22023';end if;
 end loop;
 foreach field in array array['Sale_Date','Transaction_Ref','Line_Ref','Menu_Name','Quantity','Gross_Sales','Net_Sales'] loop
  if coalesce(c->'columns'->>field,'')='' then raise exception 'Map a source column for %.',field using errcode='22023';end if;
 end loop;
 for key,v in select * from jsonb_each_text(c->'defaults') loop
  if key not in('Location_Code','Channel_Code','Discount','Tax','Status','Line_Type','Parent_Line_Ref') or length(v)>100 then raise exception 'Use supported default values.' using errcode='22023';end if;
 end loop;
 foreach field in array array['Discount','Tax','Location_Code','Channel_Code','Status','Line_Type','Parent_Line_Ref'] loop
  if coalesce(c->'columns'->>field,'')='' then
   v:=c->'defaults'->>field;
   if v is null or(field in('Discount','Tax') and v<>'0') or(field='Status' and(v<>'PAID' or c->>'paid_only' is distinct from 'true')) or(field='Line_Type' and(v<>'NORMAL' or c->>'standard_only' is distinct from 'true')) or(field='Parent_Line_Ref' and v<>'') or(field in('Location_Code','Channel_Code') and v='') then raise exception 'Map % or explicitly confirm its default.',field using errcode='22023';end if;
  end if;
 end loop;
 if coalesce(c->'columns'->>'Location_Code','')='' and not exists(select 1 from public.locations where organisation_id=org and code=coalesce(c->'locations'->>(c->'defaults'->>'Location_Code'),c->'defaults'->>'Location_Code')) then raise exception 'Choose a default outlet belonging to this restaurant.' using errcode='22023';end if;
 if coalesce(c->'columns'->>'Channel_Code','')='' and not exists(select 1 from public.restaurant_sales_channels where organisation_id=org and is_active and code<>'STANDARD' and code=coalesce(c->'channels'->>(c->'defaults'->>'Channel_Code'),c->'defaults'->>'Channel_Code')) then raise exception 'Choose an active default sales channel.' using errcode='22023';end if;
 foreach field in array array['paid_values','normal_values'] loop
  if jsonb_typeof(c->field) is distinct from 'array' or jsonb_array_length(c->field)>30 or exists(select 1 from jsonb_array_elements(c->field)x where jsonb_typeof(x)<>'string' or length(x#>>'{}') not between 1 and 60) then raise exception 'Check paid-status and standard-line values.' using errcode='22023';end if;
 end loop;
 if(select count(*) from jsonb_each(c->'locations'))>100 or(select count(*) from jsonb_each(c->'channels'))>100 then raise exception 'Use up to 100 outlet and channel translations.' using errcode='22023';end if;
 for key,v in select * from jsonb_each_text(c->'locations') loop
  if length(key) not between 1 and 40 or not exists(select 1 from public.locations where organisation_id=org and code=v) then raise exception 'Map POS outlet % to an outlet in this restaurant.',key using errcode='22023';end if;
 end loop;
 for key,v in select * from jsonb_each_text(c->'channels') loop
  if length(key) not between 1 and 40 or not exists(select 1 from public.restaurant_sales_channels where organisation_id=org and code=v and code<>'STANDARD' and is_active) then raise exception 'Map POS channel % to an active sales channel.',key using errcode='22023';end if;
 end loop;
end $$;

create function public.save_pos_sales_profile(p_organisation_id uuid,p_id uuid,p_revision integer,p_name text,p_source_system text,p_active boolean,p_config jsonb,p_menus jsonb) returns uuid language plpgsql security definer set search_path='' as $$
declare old private.pos_sales_profiles;v_profile_id uuid:=coalesce(p_id,gen_random_uuid());m jsonb;outlet public.locations;menu public.menu_items;day date;seen text[]:='{}';key text;begin
 if not private.pp_sales_write(p_organisation_id) then raise exception 'Business-wide Finance or Restaurant Administrator access required.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 if p_revision is null or p_revision<0 or length(trim(coalesce(p_name,''))) not between 1 and 80 or (length(trim(coalesce(p_source_system,''))) not between 1 and 60 or p_source_system<>trim(p_source_system) or p_source_system~'[[:cntrl:]]') or p_active is null then raise exception 'Enter a profile name and stable POS source ID.' using errcode='22023';end if;
 perform private.pp_pos_config(p_organisation_id,p_config);
 if jsonb_typeof(p_menus) is distinct from 'array' or jsonb_array_length(p_menus)>500 or octet_length(p_menus::text)>131072 then raise exception 'Use up to 500 POS menu mappings.' using errcode='22023';end if;
 select * into old from private.pos_sales_profiles where organisation_id=p_organisation_id and id=v_profile_id for update;
 if(old.id is null and p_revision<>0) or(old.id is not null and old.revision<>p_revision) then raise exception 'This POS mapping changed. Refresh before saving.' using errcode='22023';end if;
 if old.id is not null and old.source_system<>p_source_system then raise exception 'The POS source ID stays fixed to protect receipt history.' using errcode='22023';end if;
 if exists(select 1 from private.pos_sales_profiles where organisation_id=p_organisation_id and source_system=p_source_system and pos_sales_profiles.id<>v_profile_id) then raise exception 'This POS source already has a mapping. Edit its existing profile.' using errcode='22023';end if;
 insert into private.pos_sales_profiles(id,organisation_id,name,source_system,is_active,config,created_by) values(v_profile_id,p_organisation_id,trim(p_name),p_source_system,p_active,p_config,auth.uid())
 on conflict(organisation_id,id) do update set name=excluded.name,is_active=excluded.is_active,config=excluded.config,revision=pos_sales_profiles.revision+1,updated_at=clock_timestamp();
 for m in select value from jsonb_array_elements(p_menus) loop
  select * into outlet from public.locations where organisation_id=p_organisation_id and code=m->>'outlet';
  select * into menu from public.menu_items where organisation_id=p_organisation_id and code=m->>'menu';
  day:=private.pp_import_date(m->>'effective_from');key:=coalesce(outlet.code,'')||chr(31)||private.pp_sales_name(m->>'source')||chr(31)||day::text;
  if length(trim(coalesce(m->>'source',''))) not between 1 and 200 or key=any(seen) or outlet.id is null or menu.id is null or menu.brand_id<>outlet.brand_id or(menu.location_id is not null and menu.location_id<>outlet.id) then raise exception 'Choose a selling menu belonging to the mapped outlet; avoid duplicate POS names for the same date.' using errcode='22023';end if;
  seen:=array_append(seen,key);
  insert into private.sales_menu_name_matches(organisation_id,source_system,location_id,source_name_key,effective_from,source_name,menu_item_id,created_by)
  values(p_organisation_id,p_source_system,outlet.id,private.pp_sales_name(m->>'source'),day,trim(m->>'source'),menu.id,auth.uid())
  on conflict(organisation_id,source_system,location_id,source_name_key,effective_from) do update set menu_item_id=excluded.menu_item_id,source_name=excluded.source_name,created_by=excluded.created_by,created_at=clock_timestamp()
  where sales_menu_name_matches.menu_item_id is distinct from excluded.menu_item_id or sales_menu_name_matches.source_name is distinct from excluded.source_name;
 end loop;
 insert into public.audit_events(organisation_id,event_type,actor_id,entity_id,details) values(p_organisation_id,'POS_MAPPING_SAVED',auth.uid(),v_profile_id,jsonb_build_object('previous_revision',old.revision,'name',trim(p_name),'source_system',p_source_system,'active',p_active,'config',p_config,'menu_mappings',p_menus));
 return v_profile_id;
end $$;

-- Learned or corrected POS names invalidate older pending profile reviews.
create function private.pp_pos_menu_changed() returns trigger language plpgsql security definer set search_path='' as $$begin
 if(TG_OP='UPDATE' and old.menu_item_id is distinct from new.menu_item_id) or exists(select 1 from private.sales_menu_name_matches a where a.organisation_id=new.organisation_id and a.source_system=new.source_system and a.location_id=new.location_id and a.source_name_key=new.source_name_key and a.effective_from<>new.effective_from and a.menu_item_id<>new.menu_item_id) then
  update private.pos_sales_profiles set revision=revision+1,updated_at=clock_timestamp() where organisation_id=new.organisation_id and source_system=new.source_system;
 end if;return new;
end $$;
create trigger pos_profile_menu_changed after insert or update on private.sales_menu_name_matches for each row execute function private.pp_pos_menu_changed();

create function public.pos_sales_profiles(p_organisation_id uuid,p_id uuid default null) returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;begin
 if not private.pp_sales_write(p_organisation_id) then raise exception 'Business-wide Finance or Restaurant Administrator access required.' using errcode='42501';end if;
 select jsonb_build_object('profiles',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'source_system',p.source_system,'revision',p.revision,'is_active',p.is_active,'config',p.config) order by p.name,p.id) from private.pos_sales_profiles p where p.organisation_id=p_organisation_id),'[]'::jsonb),
 'menus',coalesce((select jsonb_agg(jsonb_build_object('code',m.code,'name',m.name,'brand_id',m.brand_id,'outlet_id',m.location_id,'is_active',m.is_active) order by m.name,m.code) from public.menu_items m where m.organisation_id=p_organisation_id),'[]'::jsonb),
 'outlets',coalesce((select jsonb_agg(jsonb_build_object('id',l.id,'code',l.code,'name',l.name,'brand_id',l.brand_id,'is_active',l.is_active) order by l.name,l.code) from public.locations l where l.organisation_id=p_organisation_id),'[]'::jsonb),
 'channels',coalesce((select jsonb_agg(jsonb_build_object('code',c.code,'name',c.name,'is_active',c.is_active) order by c.name,c.code) from public.restaurant_sales_channels c where c.organisation_id=p_organisation_id and c.code<>'STANDARD'),'[]'::jsonb),
 'sources',coalesce((select jsonb_agg(source_system order by source_system) from(select distinct source_system from public.sales_headers where organisation_id=p_organisation_id)x),'[]'::jsonb),
 'matches',coalesce((select jsonb_agg(to_jsonb(q) order by q.source,q.outlet) from(select distinct on(a.location_id,a.source_name_key) a.source_name source,l.code outlet,m.code menu,a.effective_from::text effective_from from private.sales_menu_name_matches a join private.pos_sales_profiles p on p.organisation_id=a.organisation_id and p.source_system=a.source_system join public.locations l on l.organisation_id=a.organisation_id and l.id=a.location_id join public.menu_items m on m.organisation_id=a.organisation_id and m.id=a.menu_item_id where a.organisation_id=p_organisation_id and p.id=p_id order by a.location_id,a.source_name_key,a.effective_from desc,a.created_at desc)q),'[]'::jsonb)) into result;return result;
end $$;

create function private.pp_pos_convert(org uuid,profile private.pos_sales_profiles,raw text) returns text language plpgsql stable security definer set search_path='' as $$
declare parsed jsonb;r jsonb;field text;column_name text;value text;result text;values text[];n integer:=0;day date;
 headers text[]:=array['Organisation_Code','Source_System','Location_Code','Sale_Date','Transaction_Ref','Line_Ref','Menu_Name','Quantity','Gross_Sales','Discount','Tax','Net_Sales','Channel_Code','Line_Type','Parent_Line_Ref','Status'];begin
 parsed:=private.pp_pos_csv(raw,profile.config->>'delimiter');
 for field,column_name in select * from jsonb_each_text(profile.config->'columns') loop
  if column_name<>'' and not(parsed->'headers'?column_name) then raise exception 'Missing POS column "%" for %. Check the saved POS mapping.',column_name,field using errcode='22023';end if;
 end loop;
 result:=array_to_string(headers,',');
 for r in select v from jsonb_array_elements(parsed->'rows')v loop
  n:=n+1;values:='{}';
  if(r?'Source_System' and r->>'Source_System'<>profile.source_system) or(r?'Organisation_Code' and r->>'Organisation_Code'<>profile.config->>'source_org') then raise exception 'POS row %: source identifiers differ from the saved mapping. Keep the original POS identity to avoid duplicate receipts.',n using errcode='22023';end if;
  if r?'Currency_Code' and r->>'Currency_Code' is distinct from (select currency_code from public.organisations where id=org) then raise exception 'POS row %: currency differs from this restaurant. No currency conversion is applied.',n using errcode='22023';end if;
  foreach field in array headers loop
   if field='Organisation_Code' then value:=profile.config->>'source_org';elsif field='Source_System' then value:=profile.source_system;
   else column_name:=profile.config->'columns'->>field;value:=case when coalesce(column_name,'')<>'' then r->>column_name else profile.config->'defaults'->>field end;end if;
   if field='Sale_Date' then
    begin
     if profile.config->>'date_format'='ISO' then day:=private.pp_import_date(value);
     else
      if value!~'^[0-9]{1,2}/[0-9]{1,2}/[0-9]{4}$' then raise exception 'date';end if;
      day:=make_date(split_part(value,'/',3)::integer,split_part(value,'/',case profile.config->>'date_format' when 'DMY' then 2 else 1 end)::integer,split_part(value,'/',case profile.config->>'date_format' when 'DMY' then 1 else 2 end)::integer);
     end if;value:=to_char(day,'YYYY-MM-DD');
    exception when others then raise exception 'POS row %: use a valid date matching the saved date format.',n using errcode='22023';end;
   elsif field in('Quantity','Gross_Sales','Discount','Tax','Net_Sales') and profile.config->>'number_format'='GROUPED' and position(',' in value)>0 then
    if value!~'^-?[0-9]{1,3}(,[0-9]{3})+(\.[0-9]+)?$' then raise exception 'POS row %: invalid grouped number in %.',n,field using errcode='22023';end if;value:=replace(value,',','');
   elsif field='Status' and profile.config->'paid_values'?value then value:='PAID';
   elsif field='Line_Type' and profile.config->'normal_values'?value then value:='NORMAL';end if;
   values:=array_append(values,'"'||replace(coalesce(value,''),'"','""')||'"');
  end loop;
  result:=result||chr(10)||array_to_string(values,',');
 end loop;
 return result;
end $$;

create function public.stage_pos_sales_import(p_organisation_id uuid,p_profile_id uuid,p_request_id uuid,p_filename text,p_csv text) returns uuid language plpgsql security definer set search_path='' as $$
declare profile private.pos_sales_profiles;v_batch uuid;old private.pos_sales_sources;converted text;begin
 if not private.pp_sales_write(p_organisation_id) then raise exception 'Sales import access required.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into profile from private.pos_sales_profiles where organisation_id=p_organisation_id and id=p_profile_id and is_active;
 if profile.id is null then raise exception 'Choose an active POS mapping for this restaurant.' using errcode='22023';end if;
 select s.* into old from private.pos_sales_sources s join public.sales_import_batches b on b.organisation_id=s.organisation_id and b.id=s.batch_id where s.organisation_id=p_organisation_id and b.request_id=p_request_id;
 if old.batch_id is not null then
  if old.profile_id<>p_profile_id or old.raw_hash<>md5(p_csv) or old.filename<>p_filename then raise exception 'This upload reference was already used. Start a fresh import.' using errcode='22023';end if;return old.batch_id;
 end if;
 converted:=private.pp_pos_convert(p_organisation_id,profile,p_csv);
 v_batch:=public.stage_sales_import(p_organisation_id,p_request_id,p_filename,converted,profile.config->>'source_org',profile.config->>'basis',(select currency_code from public.organisations where id=p_organisation_id),jsonb_build_object('locations',profile.config->'locations','channels',profile.config->'channels'));
 insert into private.pos_sales_sources values(p_organisation_id,v_batch,profile.id,profile.revision,p_csv,p_filename,md5(p_csv),to_jsonb(profile)-array['created_by']);
 return v_batch;
end $$;

create function public.restage_pos_sales_import(p_organisation_id uuid,p_batch_id uuid,p_request_id uuid,p_mappings jsonb) returns uuid language plpgsql security definer set search_path='' as $$
declare source private.pos_sales_sources;b public.sales_import_batches;v_batch uuid;begin
 if not private.pp_sales_write(p_organisation_id) then raise exception 'Sales import access required.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into source from private.pos_sales_sources where organisation_id=p_organisation_id and batch_id=p_batch_id;
 select * into b from public.sales_import_batches where organisation_id=p_organisation_id and sales_import_batches.id=p_batch_id;
 if source.batch_id is null or b.state not in('REVIEW','INVALID') or not exists(select 1 from private.pos_sales_profiles p where p.organisation_id=p_organisation_id and p.id=source.profile_id and p.revision=source.profile_revision and p.is_active) then raise exception 'The POS mapping changed or this review is closed. Start a new import using its latest mapping.' using errcode='22023';end if;
 v_batch:=public.stage_sales_import(p_organisation_id,p_request_id,b.filename,b.source_csv,b.source_organisation_code,b.net_basis,b.currency_code,p_mappings);
 insert into private.pos_sales_sources select organisation_id,v_batch,profile_id,profile_revision,raw_csv,filename,raw_hash,profile_snapshot from private.pos_sales_sources where organisation_id=p_organisation_id and batch_id=p_batch_id on conflict do nothing;return v_batch;
end $$;

alter function public.get_sales_import(uuid,uuid) rename to pp_get_sales_before_pos_profiles;
alter function public.pp_get_sales_before_pos_profiles(uuid,uuid) set schema private;
revoke all on function private.pp_get_sales_before_pos_profiles(uuid,uuid) from public,anon,authenticated;
create function public.get_sales_import(p_organisation_id uuid,p_batch_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;source private.pos_sales_sources;begin
 result:=private.pp_get_sales_before_pos_profiles(p_organisation_id,p_batch_id);select * into source from private.pos_sales_sources where organisation_id=p_organisation_id and batch_id=p_batch_id;
 if source.batch_id is not null then result:=result||jsonb_build_object('pos_profile',jsonb_build_object('id',source.profile_id,'revision',source.profile_revision,'name',source.profile_snapshot->>'name','current',exists(select 1 from private.pos_sales_profiles p where p.organisation_id=p_organisation_id and p.id=source.profile_id and p.is_active and p.revision=source.profile_revision)));end if;return result;
end $$;
alter function public.sales_import_source(uuid,uuid) rename to pp_sales_source_before_pos_profiles;
alter function public.pp_sales_source_before_pos_profiles(uuid,uuid) set schema private;
revoke all on function private.pp_sales_source_before_pos_profiles(uuid,uuid) from public,anon,authenticated;
create function public.sales_import_source(p_organisation_id uuid,p_batch_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$declare result jsonb;source private.pos_sales_sources;begin
 result:=private.pp_sales_source_before_pos_profiles(p_organisation_id,p_batch_id);select * into source from private.pos_sales_sources where organisation_id=p_organisation_id and batch_id=p_batch_id;
 if source.batch_id is not null then result:=result||jsonb_build_object('csv',source.raw_csv,'filename',source.filename,'canonical_csv',result->>'csv');end if;return result;
end $$;
alter function public.post_sales_import(uuid,uuid,jsonb) rename to pp_post_sales_before_pos_profiles;
alter function public.pp_post_sales_before_pos_profiles(uuid,uuid,jsonb) set schema private;
revoke all on function private.pp_post_sales_before_pos_profiles(uuid,uuid,jsonb) from public,anon,authenticated;
create function public.post_sales_import(p_organisation_id uuid,p_batch_id uuid,p_controls jsonb) returns jsonb language plpgsql security definer set search_path='' as $$declare source private.pos_sales_sources;begin
 if not private.pp_sales_write(p_organisation_id) then raise exception 'Sales import access required.' using errcode='42501';end if;
 perform 1 from public.organisations where id=p_organisation_id for update;
 select * into source from private.pos_sales_sources where organisation_id=p_organisation_id and batch_id=p_batch_id;
 if source.batch_id is not null and not exists(select 1 from public.sales_import_batches where organisation_id=p_organisation_id and id=p_batch_id and state='POSTED') and not exists(select 1 from private.pos_sales_profiles p where p.organisation_id=p_organisation_id and p.id=source.profile_id and p.is_active and p.revision=source.profile_revision) then raise exception 'POS mappings changed since this review. Start a new import and review the latest matches.' using errcode='22023';end if;
 return private.pp_post_sales_before_pos_profiles(p_organisation_id,p_batch_id,p_controls);
end $$;

do $$declare f record;begin
 for f in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='private' and p.proname in('pp_pos_config','pp_pos_menu_changed','pp_pos_convert') loop execute format('revoke all on function %s from public,anon,authenticated',f.sig);end loop;
 for f in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname in('save_pos_sales_profile','pos_sales_profiles','stage_pos_sales_import','restage_pos_sales_import','get_sales_import','sales_import_source','post_sales_import') loop execute format('revoke all on function %s from public,anon',f.sig);execute format('grant execute on function %s to authenticated',f.sig);end loop;
end $$;
notify pgrst,'reload schema';
commit;
