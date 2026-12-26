-- ============================================================
--  إعداد قاعدة بيانات المتجر على Supabase
--  شغّل الملف كله مرة واحدة من: SQL Editor > New query > Run
--  الملف آمن لإعادة التشغيل ولا يحذف أي بيانات
-- ============================================================
create extension if not exists pgcrypto;

create table if not exists public.settings (
  id int primary key default 1 check (id = 1),
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
insert into public.settings(id) values (1) on conflict do nothing;

create table if not exists public.categories (
  id text primary key,
  parent_id text references public.categories(id) on delete restrict,
  name text not null check (length(name) between 1 and 80),
  image text not null default '',
  sort int not null default 0,
  visible boolean not null default true
);
create index if not exists categories_parent on public.categories(parent_id);

create table if not exists public.products (
  id text primary key,
  code text not null unique,
  name text not null check (length(name) between 1 and 160),
  cats text[] not null default '{}',
  price int not null check (price >= 0),
  old_price int check (old_price is null or old_price >= 0),
  description text not null default '',
  dims jsonb not null default '{}'::jsonb,
  materials text[] not null default '{}',
  colors text[] not null default '{}',
  shape text not null default '',
  sizes jsonb not null default '[]'::jsonb,          -- [{"name":"80 سم","price":2400}]
  images text[] not null default '{}',
  stock int not null default 0 check (stock >= 0),
  active boolean not null default true,
  featured boolean not null default false,
  best boolean not null default false,
  sold int not null default 0,
  lead_time text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists products_cats on public.products using gin(cats);
create index if not exists products_created on public.products(created_at desc);

create table if not exists public.coupons (
  code text primary key check (code = upper(code) and length(code) between 2 and 30),
  type text not null check (type in ('percent','fixed')),
  value int not null check (value > 0 and (type = 'fixed' or value <= 100)),
  min_total int not null default 0,
  starts_at date,
  ends_at date,
  max_uses int,
  used int not null default 0,
  product_ids text[] not null default '{}',
  active boolean not null default true
);

create sequence if not exists public.order_number_seq start 1001;
create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  client_key text not null unique,                    -- يمنع تكرار الطلب عند الضغط مرتين
  number int not null unique default nextval('public.order_number_seq'),
  user_id uuid references auth.users(id) on delete set null,
  customer jsonb not null,
  phone text not null,
  items jsonb not null,                               -- نسخة ثابتة من الأسماء والأسعار وقت الشراء
  subtotal int not null, discount int not null default 0, shipping int not null default 0, total int not null,
  coupon text,
  payment_method text not null,
  payment_status text not null default 'unpaid' check (payment_status in ('unpaid','paid','refunded')),
  status text not null default 'new' check (status in ('new','preparing','shipped','delivered','cancelled')),
  history jsonb not null default '[]'::jsonb,
  notes text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists orders_created on public.orders(created_at desc);
create index if not exists orders_phone on public.orders(phone);
create index if not exists orders_user on public.orders(user_id);

create table if not exists public.reviews (
  id uuid primary key default gen_random_uuid(),
  product_id text not null references public.products(id) on delete cascade,
  name text not null check (length(name) between 2 and 60),
  rating int not null check (rating between 1 and 5),
  body text not null check (length(body) between 3 and 1000),
  approved boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists reviews_product on public.reviews(product_id);
create table if not exists public.subscribers (
  email text primary key check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' and length(email) < 200),
  created_at timestamptz not null default now()
);
create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(name) between 2 and 80),
  phone text not null check (length(phone) between 6 and 25),
  body text not null check (length(body) between 3 and 2000),
  done boolean not null default false,
  created_at timestamptz not null default now()
);

-- صلاحيات فريق العمل: owner كل شيء | manager كل شيء عدا الفريق | orders الطلبات والعملاء | products المنتجات والتصنيفات
create table if not exists public.staff (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  role text not null check (role in ('owner','manager','orders','products'))
);

create or replace function public.my_role() returns text
language sql stable security definer set search_path = '' as
$$ select role from public.staff where user_id = auth.uid() $$;
create or replace function public.has_role(roles text[]) returns boolean
language sql stable security definer set search_path = '' as
$$ select exists(select 1 from public.staff where user_id = auth.uid() and role = any(roles)) $$;

-- أول حساب يطلب الملكية يصبح مالك المتجر، ثم يُغلق الباب نهائيًا
create or replace function public.claim_owner() returns text
language plpgsql security definer set search_path = '' as $$
declare mail text;
begin
  if auth.uid() is null then raise exception 'سجّل الدخول أولًا'; end if;
  lock table public.staff in exclusive mode;
  if exists(select 1 from public.staff) then raise exception 'المتجر له مالك بالفعل'; end if;
  select email into mail from auth.users where id = auth.uid();
  insert into public.staff values (auth.uid(), coalesce(mail,''), 'owner');
  return 'owner';
end $$;

create or replace function public.add_staff(p_email text, p_role text) returns void
language plpgsql security definer set search_path = '' as $$
declare uid uuid;
begin
  if not public.has_role(array['owner']) then raise exception 'غير مسموح'; end if;
  select id into uid from auth.users where lower(email) = lower(trim(p_email));
  if uid is null then raise exception 'لا يوجد حساب بهذا البريد. اطلب من الموظف إنشاء حساب في المتجر أولًا'; end if;
  if uid = auth.uid() then raise exception 'لا يمكنك تغيير صلاحيتك'; end if;
  insert into public.staff values (uid, lower(trim(p_email)), p_role) on conflict (user_id) do update set role = excluded.role;
end $$;

-- حساب الكوبون على الخادم
create or replace function public.coupon_discount(p_code text, p_items jsonb) returns int
language plpgsql stable security definer set search_path = '' as $$
declare c public.coupons; base bigint; whole bigint; today date := (now() at time zone 'Africa/Cairo')::date;
begin
  select * into c from public.coupons where code = upper(trim(p_code));
  if c.code is null or not c.active then raise exception 'كود الخصم غير صحيح'; end if;
  if c.starts_at is not null and today < c.starts_at then raise exception 'كود الخصم لم يبدأ بعد'; end if;
  if c.ends_at is not null and today > c.ends_at then raise exception 'انتهت صلاحية كود الخصم'; end if;
  if c.max_uses is not null and c.used >= c.max_uses then raise exception 'تم استخدام كود الخصم بالكامل'; end if;
  select coalesce(sum((i->>'price')::bigint * (i->>'qty')::int),0),
         coalesce(sum((i->>'price')::bigint * (i->>'qty')::int) filter (where cardinality(c.product_ids)=0 or i->>'id' = any(c.product_ids)),0)
    into whole, base from jsonb_array_elements(p_items) i;
  if whole < c.min_total then raise exception 'الحد الأدنى لاستخدام الكود % جنيه', c.min_total; end if;
  if base = 0 then raise exception 'الكود لا يسري على منتجات السلة'; end if;
  if c.type = 'percent' then return floor(base * c.value / 100.0 + 0.5); end if;
  return least(base, c.value);
end $$;

-- يبني أسطر الطلب من أسعار قاعدة البيانات، ويتجاهل أي سعر قادم من المتصفح
create or replace function public.price_items(p_items jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare i jsonb; p public.products; s jsonb; q int; pr int; out jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) = 0 then raise exception 'السلة فارغة'; end if;
  if jsonb_array_length(p_items) > 60 then raise exception 'عدد الأصناف كبير'; end if;
  for i in select * from jsonb_array_elements(p_items) loop
    q := (i->>'qty')::int;
    if q is null or q < 1 or q > 99 then raise exception 'كمية غير صحيحة'; end if;
    select * into p from public.products where id = i->>'id' and active;
    if p.id is null then raise exception 'أحد المنتجات لم يعد متاحًا'; end if;
    pr := p.price;
    if jsonb_array_length(p.sizes) > 0 then
      select x into s from jsonb_array_elements(p.sizes) x where x->>'name' = i->>'size' limit 1;
      if s is null then raise exception 'اختر مقاس %', p.name; end if;
      pr := coalesce((s->>'price')::int, p.price);
    end if;
    out := out || jsonb_build_object('id',p.id,'code',p.code,'name',p.name,'image',coalesce(p.images[1],''),
      'size',case when jsonb_array_length(p.sizes)>0 then i->>'size' else '' end,
      'color',case when i->>'color' = any(p.colors) then i->>'color' else '' end,'qty',q,'price',pr);
  end loop;
  return out;
end $$;

create or replace function public.check_coupon(p_code text, p_items jsonb) returns int
language sql stable security definer set search_path = '' as
$$ select public.coupon_discount(p_code, public.price_items(p_items)) $$;

create or replace function public.place_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare its jsonb; r record; sub int; dis int := 0; shp int; st jsonb; z jsonb; o public.orders; cust jsonb; ph text; code text; pm text;
begin
  if length(coalesce(p->>'client_key','')) < 10 then raise exception 'طلب غير صالح'; end if;
  perform pg_advisory_xact_lock(hashtext(p->>'client_key'));
  select * into o from public.orders where client_key = p->>'client_key';
  if o.id is not null then return jsonb_build_object('number',o.number,'total',o.total,'items',o.items,'subtotal',o.subtotal,'discount',o.discount,'shipping',o.shipping,'ship_tbd',o.customer->'ship_tbd'); end if;
  cust := p->'customer'; ph := regexp_replace(coalesce(cust->>'phone',''),'\D','','g');
  if ph !~ '^01[0125][0-9]{8}$' then raise exception 'رقم الهاتف غير صحيح'; end if;
  if length(trim(coalesce(cust->>'name',''))) < 3 or length(cust->>'name') > 80 then raise exception 'اكتب الاسم بالكامل'; end if;
  if length(trim(coalesce(cust->>'address',''))) < 8 or length(cust->>'address') > 400 then raise exception 'اكتب العنوان بالتفصيل'; end if;
  if (select count(*) from public.orders where phone = ph and created_at > now() - interval '1 hour') >= 5 then raise exception 'تم تسجيل طلبات كثيرة بهذا الرقم. تواصل معنا'; end if;
  its := public.price_items(p->'items');
  -- حجز المخزون بترتيب ثابت لمنع التعارض بين طلبين في نفس اللحظة
  for r in select i->>'id' id, sum((i->>'qty')::int)::int q, max(i->>'name') n from jsonb_array_elements(its) i group by 1 order by 1 loop
    update public.products set stock = stock - r.q, sold = sold + r.q where id = r.id and stock >= r.q;
    if not found then raise exception 'الكمية المطلوبة من % غير متاحة', r.n; end if;
  end loop;
  select sum((i->>'price')::int * (i->>'qty')::int) into sub from jsonb_array_elements(its) i;
  code := nullif(upper(trim(coalesce(p->>'coupon',''))),'');
  if code is not null then
    perform 1 from public.coupons c where c.code = upper(trim(p->>'coupon')) for update;
    dis := public.coupon_discount(code, its);
    update public.coupons c set used = used + 1 where c.code = upper(trim(p->>'coupon'));
  end if;
  select data into st from public.settings where id = 1;
  select x into z from jsonb_array_elements(coalesce(st->'zones','[]'::jsonb)) x where x->>'name' = cust->>'gov' limit 1;
  if z is null then raise exception 'اختر المحافظة'; end if;
  shp := coalesce((z->>'fee')::int, 0);   -- بدون سعر: يُحدد عند التأكيد
  if coalesce((st->>'freeShip')::int,0) > 0 and sub - dis >= (st->>'freeShip')::int then shp := 0; end if;
  pm := p->>'payment_method';
  if not exists(select 1 from jsonb_array_elements(coalesce(st->'payments','[]'::jsonb)) x where x->>'id' = pm and (x->>'on')::boolean) then raise exception 'اختر وسيلة الدفع'; end if;
  insert into public.orders(client_key,user_id,customer,phone,items,subtotal,discount,shipping,total,coupon,payment_method,notes,history)
  values (p->>'client_key',auth.uid(),
    jsonb_build_object('name',trim(cust->>'name'),'phone',ph,'email',left(coalesce(cust->>'email',''),160),'gov',cust->>'gov','city',left(coalesce(cust->>'city',''),80),'address',trim(cust->>'address'),'ship_tbd',(z->>'fee') is null and not (coalesce((st->>'freeShip')::int,0) > 0 and sub - dis >= (st->>'freeShip')::int)),
    ph,its,sub,dis,shp,sub-dis+shp,code,pm,left(coalesce(p->>'notes',''),500),jsonb_build_array(jsonb_build_object('s','new','at',now())))
  returning * into o;
  return jsonb_build_object('number',o.number,'total',o.total,'items',o.items,'subtotal',o.subtotal,'discount',o.discount,'shipping',o.shipping,'ship_tbd',o.customer->'ship_tbd');
end $$;

create or replace function public.track_order(p_number int, p_phone text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('number',number,'status',status,'payment_status',payment_status,'history',history,'items',items,'subtotal',subtotal,'discount',discount,'shipping',shipping,'ship_tbd',customer->'ship_tbd','total',total,'created_at',created_at)
  from public.orders where number = p_number and phone = regexp_replace(p_phone,'\D','','g') $$;

create or replace function public.set_order(p_id uuid, p_status text, p_payment text) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.orders; r record;
begin
  if not public.has_role(array['owner','manager','orders']) then raise exception 'غير مسموح'; end if;
  select * into o from public.orders where id = p_id for update;
  if o.id is null then raise exception 'الطلب غير موجود'; end if;
  if o.status = 'cancelled' and p_status <> 'cancelled' then raise exception 'الطلب ملغي ولا يمكن إعادة فتحه'; end if;
  if p_status = 'cancelled' and o.status <> 'cancelled' then
    for r in select i->>'id' id, sum((i->>'qty')::int)::int q from jsonb_array_elements(o.items) i group by 1 order by 1 loop
      update public.products set stock = stock + r.q, sold = greatest(0, sold - r.q) where id = r.id;
    end loop;
  end if;
  update public.orders set status = p_status, payment_status = p_payment,
    history = case when status <> p_status then history || jsonb_build_object('s',p_status,'at',now(),'by',auth.uid()) else history end where id = p_id;
end $$;

-- ---------- الحماية: لا قراءة ولا كتابة إلا بسياسة صريحة ----------
do $$ declare t text; begin
  foreach t in array array['settings','categories','products','coupons','orders','reviews','subscribers','messages','staff'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;
grant usage on schema public to anon, authenticated;
grant select on public.settings, public.categories, public.products, public.reviews to anon, authenticated;
grant insert on public.reviews, public.subscribers, public.messages to anon, authenticated;
grant select, insert, update, delete on public.categories, public.products, public.coupons, public.reviews, public.subscribers, public.messages to authenticated;
grant update on public.settings to authenticated;
grant select on public.orders to authenticated;              -- التعديل عبر set_order فقط، ولا يوجد حذف
grant select, delete on public.staff to authenticated;

do $$ declare p record; begin
  for p in select policyname, tablename from pg_policies where schemaname='public' and policyname like 'store_%' loop
    execute format('drop policy %I on public.%I', p.policyname, p.tablename); end loop; end $$;
create policy store_r on public.settings for select using (true);
create policy store_u on public.settings for update to authenticated using (public.has_role(array['owner','manager'])) with check (public.has_role(array['owner','manager']));
create policy store_r on public.categories for select using (true);
create policy store_w on public.categories for all to authenticated using (public.has_role(array['owner','manager','products'])) with check (public.has_role(array['owner','manager','products']));
create policy store_r on public.products for select using (active or public.my_role() is not null);
create policy store_w on public.products for all to authenticated using (public.has_role(array['owner','manager','products'])) with check (public.has_role(array['owner','manager','products']));
create policy store_w on public.coupons for all to authenticated using (public.has_role(array['owner','manager'])) with check (public.has_role(array['owner','manager']));
create policy store_r on public.orders for select to authenticated using (user_id = auth.uid() or public.has_role(array['owner','manager','orders']));
create policy store_r on public.reviews for select using (approved or public.has_role(array['owner','manager']));
create policy store_i on public.reviews for insert with check (approved = false or public.has_role(array['owner','manager']));
create policy store_w on public.reviews for all to authenticated using (public.has_role(array['owner','manager'])) with check (public.has_role(array['owner','manager']));
create policy store_i on public.subscribers for insert with check (true);
create policy store_w on public.subscribers for all to authenticated using (public.has_role(array['owner','manager'])) with check (public.has_role(array['owner','manager']));
create policy store_i on public.messages for insert with check (done = false);
create policy store_w on public.messages for all to authenticated using (public.has_role(array['owner','manager','orders'])) with check (public.has_role(array['owner','manager','orders']));
create policy store_r on public.staff for select to authenticated using (user_id = auth.uid() or public.has_role(array['owner']));
create policy store_d on public.staff for delete to authenticated using (public.has_role(array['owner']) and user_id <> auth.uid());

revoke execute on function public.my_role(), public.has_role(text[]), public.claim_owner(), public.add_staff(text,text), public.coupon_discount(text,jsonb),
  public.price_items(jsonb), public.check_coupon(text,jsonb), public.place_order(jsonb), public.track_order(int,text), public.set_order(uuid,text,text) from public, anon, authenticated;
grant execute on function public.my_role(), public.has_role(text[]) to anon, authenticated;
grant execute on function public.check_coupon(text,jsonb), public.place_order(jsonb), public.track_order(int,text) to anon, authenticated;
grant execute on function public.claim_owner(), public.add_staff(text,text), public.set_order(uuid,text,text) to authenticated;

-- ---------- مخزن الصور ----------
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values ('media','media',true,5242880,array['image/webp','image/jpeg','image/png']) on conflict (id) do nothing;
do $$ begin
  drop policy if exists store_media_i on storage.objects; drop policy if exists store_media_d on storage.objects;
  create policy store_media_i on storage.objects for insert to authenticated with check (bucket_id='media' and public.has_role(array['owner','manager','products']));
  create policy store_media_d on storage.objects for delete to authenticated using (bucket_id='media' and public.has_role(array['owner','manager','products']));
end $$;
