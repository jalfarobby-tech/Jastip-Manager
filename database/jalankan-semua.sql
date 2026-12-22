-- GABUNGAN: pengiriman + optimasi + optimasi-2. Tempel semuanya di Supabase > SQL Editor > New query, lalu tekan Run satu kali.
-- Aman diulang berapa kali pun. Syarat: schema dasar (tabel shops, trips, items, dst.) sudah pernah dijalankan.

-- ===== 1) Pengiriman dan info pembayaran =====
alter table shops add column if not exists pay_info text;

create table if not exists deliveries (
  id          uuid primary key default gen_random_uuid(),
  shop_id     uuid not null references shops(id) on delete cascade,
  trip_id     uuid not null references trips(id) on delete cascade,
  customer_id uuid not null references customers(id) on delete cascade,
  status      text not null check (status in ('told','packed','sent')),
  resi        text not null default '',
  unique (trip_id, customer_id)
);
alter table deliveries enable row level security;
drop policy if exists deliveries_all on deliveries;
create policy deliveries_all on deliveries for all
  using (has_role(shop_id, array['owner','pencatat']::member_role[]))
  with check (has_role(shop_id, array['owner','pencatat']::member_role[]));

drop policy if exists shops_owner_upd on shops;
create policy shops_owner_upd on shops for update
  using (has_role(id, array['owner']::member_role[])) with check (has_role(id, array['owner']::member_role[]));


-- ===== 2) Optimasi: indeks, RLS ringan, Realtime =====
-- 1) indeks shop_id (hampir semua query dan aturan RLS memfilter dengannya)
-- 2) aturan RLS: fungsi akses dibungkus (select ...) agar dihitung sekali per query, bukan per baris
-- 3) aktifkan Realtime untuk tabel yang dipantau aplikasi

-- ---------- 1) indeks ----------
create index if not exists trips_shop_idx          on trips (shop_id);
create index if not exists trip_pricing_shop_idx   on trip_pricing (shop_id);
create index if not exists items_shop_idx          on items (shop_id);
create index if not exists item_purchases_shop_idx on item_purchases (shop_id);
create index if not exists customers_shop_idx      on customers (shop_id);
create index if not exists order_lines_shop_idx    on order_lines (shop_id);
create index if not exists payments_shop_idx       on payments (shop_id);
create index if not exists deliveries_shop_idx     on deliveries (shop_id);
create index if not exists members_shop_idx        on members (shop_id, user_id);

-- ---------- 2) RLS lebih ringan (hasil akses sama persis) ----------
alter policy shops_read    on shops   using ((select is_member(id)));
alter policy members_read  on members using (user_id = (select auth.uid()) or (select has_role(shop_id, array['owner']::member_role[])));
alter policy members_owner on members
  using ((select has_role(shop_id, array['owner']::member_role[])))
  with check ((select has_role(shop_id, array['owner']::member_role[])));
alter policy trips_read    on trips   using ((select is_member(shop_id)));
alter policy trips_owner   on trips
  using ((select has_role(shop_id, array['owner']::member_role[])))
  with check ((select has_role(shop_id, array['owner']::member_role[])));
alter policy pricing_owner on trip_pricing
  using ((select has_role(shop_id, array['owner']::member_role[])))
  with check ((select has_role(shop_id, array['owner']::member_role[])));
alter policy items_read    on items   using ((select is_member(shop_id)));
alter policy items_ins     on items   with check ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
alter policy items_upd     on items
  using ((select has_role(shop_id, array['owner','pencatat','pembeli']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pencatat','pembeli']::member_role[])));
alter policy items_del     on items   using ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
alter policy purchases_all on item_purchases
  using ((select has_role(shop_id, array['owner','pembeli']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pembeli']::member_role[])));
alter policy customers_all on customers
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
alter policy lines_all     on order_lines
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
alter policy payments_all  on payments
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
alter policy import_log_all on import_log
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
alter policy deliveries_all on deliveries
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
alter policy shops_owner_upd on shops
  using ((select has_role(id, array['owner']::member_role[])))
  with check ((select has_role(id, array['owner']::member_role[])));

-- ---------- 3) Realtime ----------
do $$
declare t text;
begin
  foreach t in array array['trips','items','customers','order_lines','payments','deliveries'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname='supabase_realtime' and schemaname='public' and tablename=t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;


-- ===== 3) Optimasi lanjutan =====

-- Kunci asing yang belum punya indeks: tanpa ini, menghapus pelanggan memindai seluruh tabel anak.
create index if not exists payments_customer_idx   on payments (customer_id);
create index if not exists deliveries_customer_idx on deliveries (customer_id);
create index if not exists order_lines_customer_idx on order_lines (customer_id);

-- Perubahan harga/kurs trip juga dikabarkan lewat Realtime (aplikasi memuat ulang daftar trip saja).
do $$
begin
  if not exists (select 1 from pg_publication_tables
                 where pubname='supabase_realtime' and schemaname='public' and tablename='trip_pricing') then
    alter publication supabase_realtime add table public.trip_pricing;
  end if;
end $$;

-- Perbarui statistik supaya perencana query memakai indeks dengan benar.
analyze trips; analyze items; analyze order_lines; analyze payments; analyze deliveries; analyze customers;

notify pgrst, 'reload schema';


-- ===== 4) Bayar dulu, baru belanja =====
-- Pesanan baru baru tampil di daftar belanja petugas setelah pelanggan lunas (dikonfirmasi pencatat).
-- Pesanan lama otomatis dianggap sudah dibayar (default true), jadi daftar belanja yang sudah ada tidak berubah.

alter table order_lines add column if not exists released boolean not null default true;

create or replace function shopping_list(p_trip uuid)
returns table (item_id uuid, code text, name text, store text, price numeric, status text, bought_qty integer, ordered_qty integer)
language sql stable security definer set search_path = public as $$
  select i.id, i.code, i.name, i.store, i.price, i.status, i.bought_qty,
         coalesce(sum(l.qty) filter (where not l.cancelled and l.released), 0)::int
  from items i
  left join order_lines l on l.trip_id = i.trip_id and l.code = i.code
  where i.trip_id = p_trip and is_member(i.shop_id)
  group by i.id;
$$;


notify pgrst, 'reload schema';


-- ===== 5) Harga jual bebas per barang =====
-- Selain otomatis (kurs + fee trip), pencatat dan owner bisa mengisi harga jual sendiri per barang (mis. modal 100.000, jual 150.000).

alter table items add column if not exists sell_fixed numeric(14,0);   -- kosong = otomatis

create or replace function items_set_sell_price() returns trigger
language plpgsql security definer set search_path = public as $$
declare tp trip_pricing;
begin
  if new.sell_fixed is not null then
    new.sell_price := new.sell_fixed;
    return new;
  end if;
  select * into tp from trip_pricing where trip_id = new.trip_id;
  if found then
    new.sell_price := ceil((new.price * tp.rate * (1 + tp.fee_pct/100) + tp.fee_flat) / tp.round_to - 0.000001) * tp.round_to;
  else
    new.sell_price := null;
  end if;
  return new;
end $$;

drop trigger if exists items_price on items;
create trigger items_price before insert or update of price, trip_id, sell_fixed on items
  for each row execute function items_set_sell_price();

-- petugas belanja tidak boleh mengubah harga jual
create or replace function items_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if has_role(old.shop_id, array['pembeli']::member_role[])
     and (new.code <> old.code or new.name <> old.name or new.price <> old.price
          or new.store is distinct from old.store or new.stock_cap is distinct from old.stock_cap
          or new.trip_id <> old.trip_id or new.sell_fixed is distinct from old.sell_fixed) then
    raise exception 'pembeli hanya boleh mengubah status pembelian';
  end if;
  return new;
end $$;

notify pgrst, 'reload schema';

-- ===== 6) Pesan mandiri + bayar QRIS manual =====
-- PESAN MANDIRI + BAYAR QRIS MANUAL
-- Pelanggan memesan sendiri lewat halaman order.html, bayar penuh lewat QRIS toko, lalu unggah bukti bayar.
-- Pemilik atau pencatat mengecek mutasi, lalu menekan "Lunas". Baru setelah itu pesanan masuk daftar belanja.
--
-- Jalankan sekali di Supabase > SQL Editor > New query > Run. Aman diulang.
-- Syarat: schema-lengkap.sql dan tambahan-bayar-dulu.sql sudah pernah dijalankan.
--
-- Prinsip keamanan:
--  * Pengunjung (anon) TIDAK punya akses langsung ke tabel apa pun. Semua lewat fungsi kecil di bawah.
--    Jadi harga selalu dihitung server (tidak bisa dipalsukan dari browser), dan harga beli, kurs, untung,
--    serta pesanan orang lain tidak pernah bisa dibaca pengunjung.
--  * Bukti bayar disimpan di bucket privat. Hanya pemilik dan pencatat toko itu yang bisa melihatnya.
--  * Tiap pesanan punya "kunci rahasia" acak. Hanya pembuat pesanan yang bisa mengunggah bukti dan melihat statusnya.

-- ============================================================
-- 1) Kolom baru
-- ============================================================
alter table shops add column if not exists qris_path text;      -- gambar QRIS di bucket 'publik'
alter table shops add column if not exists pesan_info text;     -- catatan di halaman pesan (mis. kontak WA admin)
alter table trips add column if not exists public_code text;    -- kode tautan halaman pesan
alter table trips add column if not exists public_open boolean not null default false;
create unique index if not exists trips_public_code_uq on trips (public_code) where public_code is not null;

-- Info tampilan katalog per barang (dipisah supaya tabel items dan sinkronisasi aplikasi tidak berubah)
create table if not exists item_publik (
  item_id    uuid primary key references items(id) on delete cascade,
  shop_id    uuid not null references shops(id) on delete cascade,
  category   text,
  photo_path text,
  visible    boolean not null default true
);
create index if not exists item_publik_shop_idx on item_publik (shop_id);

-- Profil toko untuk halaman pesan (isi sendiri oleh pemilik): tentang, kota, wa, ig, sejak, qris_nama
alter table shops add column if not exists profil jsonb not null default '{}'::jsonb;

-- ============================================================
-- 2) Pesanan dari pelanggan (area tunggu sebelum lunas)
-- ============================================================
create table if not exists orders (
  id            uuid primary key default gen_random_uuid(),
  shop_id       uuid not null references shops(id) on delete cascade,
  trip_id       uuid not null references trips(id) on delete cascade,
  code          text not null unique,                 -- kode order untuk pelanggan, mis. JM-7K3Q9X
  secret        text not null,                        -- kunci rahasia pembuat pesanan
  name          text not null,
  phone         text not null,                        -- sudah dirapikan: 08xxxxxxxx
  method        text not null check (method in ('kirim','ambil')),
  address       text,
  note          text,
  total         numeric(14,0) not null check (total > 0),
  status        text not null default 'menunggu_bayar'
                check (status in ('menunggu_bayar','menunggu_verifikasi','lunas','ditolak','batal')),
  proof_path    text,                                 -- lokasi bukti bayar di bucket 'bukti-bayar'
  proof_at      timestamptz,
  reject_reason text,
  expires_at    timestamptz not null default now() + interval '24 hours',
  created_at    timestamptz not null default now(),
  verified_at   timestamptz,
  verified_by   uuid references auth.users(id),
  customer_id   uuid references customers(id) on delete set null,
  proof_deleted boolean not null default false
);
alter table orders alter column expires_at set default now() + interval '24 hours';
create index if not exists orders_shop_status_idx on orders (shop_id, status);
create index if not exists orders_trip_status_idx on orders (trip_id, status);
create index if not exists orders_phone_idx on orders (trip_id, phone);

create table if not exists order_items (
  id         uuid primary key default gen_random_uuid(),
  order_id   uuid not null references orders(id) on delete cascade,
  shop_id    uuid not null references shops(id) on delete cascade,
  item_id    uuid references items(id) on delete set null,
  code       text not null,
  name       text not null,
  qty        integer not null check (qty > 0 and qty <= 99),
  unit_price numeric(14,0) not null check (unit_price >= 0),
  variant    text
);
create index if not exists order_items_order_idx on order_items (order_id);
create index if not exists order_items_item_idx on order_items (item_id);
create index if not exists order_items_shop_idx on order_items (shop_id);

-- Ulasan hanya dari pembeli yang pesanannya Lunas, dan baru tampil setelah disetujui tim toko
create table if not exists ulasan (
  id         uuid primary key default gen_random_uuid(),
  shop_id    uuid not null references shops(id) on delete cascade,
  order_id   uuid not null unique references orders(id) on delete cascade,
  nama       text not null,
  rating     smallint not null check (rating between 1 and 5),
  teks       text,
  status     text not null default 'menunggu' check (status in ('menunggu','tampil','sembunyi')),
  created_at timestamptz not null default now()
);
create index if not exists ulasan_shop_idx on ulasan (shop_id, status, created_at desc);

-- ============================================================
-- 3) Row Level Security: tertutup untuk publik, terbuka hanya untuk tim toko
-- ============================================================
alter table orders      enable row level security;
alter table order_items enable row level security;
alter table item_publik enable row level security;

drop policy if exists orders_read on orders;
create policy orders_read on orders for select
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
drop policy if exists orders_del on orders;
create policy orders_del on orders for delete
  using ((select has_role(shop_id, array['owner']::member_role[])));

drop policy if exists order_items_read on order_items;
create policy order_items_read on order_items for select
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])));

drop policy if exists item_publik_all on item_publik;
create policy item_publik_all on item_publik for all
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pencatat']::member_role[])));

-- Hak akses tabel untuk tim toko yang login (RLS tetap yang menentukan siapa boleh apa).
-- Tabel baru tidak otomatis mendapat hak ini di proyek ini, jadi diberikan di sini.
grant select on orders, order_items to authenticated;
grant delete on orders to authenticated;
grant select, insert, update, delete on item_publik to authenticated;
grant execute on all functions in schema public to authenticated;

alter table ulasan enable row level security;
drop policy if exists ulasan_read on ulasan;
create policy ulasan_read on ulasan for select
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
drop policy if exists ulasan_upd on ulasan;
create policy ulasan_upd on ulasan for update
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])))
  with check ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
drop policy if exists ulasan_del on ulasan;
create policy ulasan_del on ulasan for delete
  using ((select has_role(shop_id, array['owner','pencatat']::member_role[])));
grant select, delete on ulasan to authenticated;
grant update (status) on ulasan to authenticated;

-- Pengunjung tidak boleh menyentuh tabel sama sekali (RLS sudah menolak, ini lapisan kedua)
revoke all on orders, order_items, item_publik, ulasan from anon;

-- ============================================================
-- 4) Fungsi bantu
-- ============================================================
create or replace function norm_hp(p text) returns text
language sql immutable as $$
  select case
    when d = '' then ''
    when d like '62%' then '0' || substr(d, 3)
    when d like '8%'  then '0' || d
    else d end
  from (select regexp_replace(coalesce(p,''), '\D', '', 'g') as d) x;
$$;

-- Sisa stok barang untuk dipesan (null = tanpa batas). Pesanan yang masih menunggu ikut dihitung.
create or replace function stok_sisa(p_item uuid) returns integer
language sql stable security definer set search_path = public as $$
  select case when i.stock_cap is null then null else greatest(0,
      i.stock_cap
      - coalesce((select sum(l.qty) from order_lines l where l.trip_id = i.trip_id and l.code = i.code and not l.cancelled), 0)
      - coalesce((select sum(oi.qty) from order_items oi join orders o on o.id = oi.order_id
                  where oi.item_id = i.id
                    and (o.status = 'menunggu_verifikasi' or (o.status = 'menunggu_bayar' and o.expires_at > now()))), 0)
    )::int end
  from items i where i.id = p_item;
$$;
revoke all on function stok_sisa(uuid) from public, anon, authenticated;

create or replace function folder_shop(p text) returns uuid
language plpgsql immutable as $$
begin return split_part(p, '/', 1)::uuid; exception when others then return null; end $$;

-- ============================================================
-- 5) Fungsi untuk pengunjung (halaman order.html)
-- ============================================================

-- 5a) Katalog: hanya kolom aman. Tidak ada harga beli, kurs, atau data pesanan.
create or replace function katalog_publik(p_code text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare t trips; s shops; arr jsonb; prof jsonb; v_done int; v_cnt int; v_rat numeric; ul jsonb;
begin
  select * into t from trips where public_code = upper(trim(p_code));
  if not found then return jsonb_build_object('ada', false); end if;
  select * into s from shops where id = t.shop_id;
  prof := jsonb_build_object(
    'tentang', left(coalesce(s.profil->>'tentang',''), 300), 'kota', left(coalesce(s.profil->>'kota',''), 60),
    'wa', left(regexp_replace(coalesce(s.profil->>'wa',''), '\D', '', 'g'), 16), 'ig', left(regexp_replace(coalesce(s.profil->>'ig',''), '[^A-Za-z0-9._]', '', 'g'), 40),
    'sejak', left(regexp_replace(coalesce(s.profil->>'sejak',''), '\D', '', 'g'), 4), 'qris_nama', left(coalesce(s.profil->>'qris_nama',''), 60), 'warna', case when s.profil->>'warna' in ('hijau','biru','terakota','plum','hitam','teal') then s.profil->>'warna' else 'hijau' end, 'logo', case when s.profil->>'logo' ~ '^[0-9a-f-]{36}/logo-[a-z0-9]+\.webp$' then s.profil->>'logo' else null end);
  select count(*) into v_done from orders where shop_id = s.id and status = 'lunas';
  select count(*), round(avg(rating)::numeric, 1) into v_cnt, v_rat from ulasan where shop_id = s.id and status = 'tampil';
  select coalesce(jsonb_agg(jsonb_build_object('nama', x.nama, 'rating', x.rating, 'teks', x.teks, 'tgl', x.created_at) order by x.created_at desc), '[]'::jsonb)
    into ul from (select nama, rating, teks, created_at from ulasan where shop_id = s.id and status = 'tampil' order by created_at desc limit 8) x;
  if not t.public_open then
    return jsonb_build_object('ada', true, 'buka', false, 'toko', s.name, 'trip', t.name, 'profil', prof);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', x.id, 'nama', x.name, 'harga', x.sell_price, 'kat', x.cat, 'foto', x.photo, 'sisa', x.sisa)
           order by x.cat nulls last, x.name), '[]'::jsonb)
    into arr
  from (
    select i.id, i.name, i.sell_price, nullif(trim(ip.category), '') as cat, ip.photo_path as photo, stok_sisa(i.id) as sisa
    from items i left join item_publik ip on ip.item_id = i.id
    where i.trip_id = t.id and i.status <> 'habis' and i.sell_price is not null and coalesce(ip.visible, true)
    limit 300
  ) x;
  return jsonb_build_object('ada', true, 'buka', true, 'toko', s.name, 'trip', t.name, 'deadline', t.deadline,
                            'qris', s.qris_path, 'info', s.pesan_info, 'profil', prof, 'selesai', v_done,
                            'rating', v_rat, 'jml_ulasan', v_cnt, 'ulasan', ul, 'items', arr);
end $$;

-- 5b) Buat pesanan. Harga diambil dari server. Stok dikunci supaya tidak terjual dua kali.
create or replace function buat_pesanan_publik(
  p_code text, p_nama text, p_wa text, p_metode text, p_alamat text, p_catatan text, p_items jsonb
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  t trips; v_nama text; v_hp text; v_alamat text; v_cat text;
  v_ids uuid[]; v_n int; r record; v_total numeric := 0; v_sisa int;
  v_code text; v_secret text; v_id uuid := gen_random_uuid(); v_try int := 0;
  v_alpha constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  v_path text;
begin
  select * into t from trips where public_code = upper(trim(p_code)) and public_open;
  if not found then raise exception 'Pemesanan untuk trip ini sedang ditutup.'; end if;

  v_nama := left(regexp_replace(trim(coalesce(p_nama,'')), '\s+', ' ', 'g'), 60);
  if char_length(v_nama) < 2 then raise exception 'Isi nama kamu dulu.'; end if;
  v_hp := norm_hp(p_wa);
  if char_length(v_hp) < 9 or char_length(v_hp) > 15 then raise exception 'Nomor WhatsApp belum benar.'; end if;
  if p_metode not in ('kirim','ambil') then raise exception 'Pilih dikirim atau diambil.'; end if;
  v_alamat := left(trim(coalesce(p_alamat,'')), 400);
  if p_metode = 'kirim' and char_length(v_alamat) < 10 then raise exception 'Alamat pengiriman belum lengkap.'; end if;
  v_cat := left(trim(coalesce(p_catatan,'')), 300);

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Keranjang masih kosong.'; end if;
  if jsonb_array_length(p_items) > 50 then raise exception 'Terlalu banyak jenis barang dalam satu pesanan (maksimal 50).'; end if;

  begin
    select array_agg((e->>'id')::uuid) into v_ids from jsonb_array_elements(p_items) e;
  exception when others then raise exception 'Data barang tidak valid. Muat ulang halaman lalu coba lagi.'; end;
  select count(distinct x) into v_n from unnest(v_ids) x;
  if v_n <> array_length(v_ids, 1) then raise exception 'Ada barang yang terpilih dua kali.'; end if;

  -- batas penyalahgunaan: satu nomor maksimal 3 pesanan yang belum dibayar; satu trip maksimal 400 antrean
  if (select count(*) from orders where trip_id = t.id and phone = v_hp and status = 'menunggu_bayar' and expires_at > now()) >= 3 then
    raise exception 'Kamu masih punya 3 pesanan yang belum dibayar. Selesaikan atau batalkan dulu.';
  end if;
  if (select count(*) from orders where trip_id = t.id and status in ('menunggu_bayar','menunggu_verifikasi')) >= 400 then
    raise exception 'Antrean pesanan sedang penuh. Coba lagi nanti ya.';
  end if;

  if (select count(*) from orders where trip_id = t.id and created_at > now() - interval '10 minutes') >= 40 then
    raise exception 'Pesanan sedang ramai sekali. Tunggu sebentar lalu coba lagi.';
  end if;

  perform 1 from items where id = any(v_ids) order by id for update;

  v_code := null;
  loop
    v_try := v_try + 1;
    v_code := 'JM-' || (select string_agg(substr(v_alpha, 1 + floor(random() * length(v_alpha))::int, 1), '') from generate_series(1, 6));
    exit when not exists (select 1 from orders where code = v_code) or v_try > 20;
  end loop;
  v_secret := replace(gen_random_uuid()::text, '-', '');
  v_path := t.shop_id || '/' || v_id || '-' || substr(v_secret, 1, 12) || '.webp';

  -- hitung total dari harga server
  for r in
    select i.id, i.code, i.name, i.sell_price, i.status, i.trip_id, coalesce(ip.visible, true) as vis,
           (e->>'qty')::int as qty, left(trim(coalesce(e->>'varian','')), 80) as varian
    from jsonb_array_elements(p_items) e
    join items i on i.id = (e->>'id')::uuid
    left join item_publik ip on ip.item_id = i.id
  loop
    if r.trip_id <> t.id or r.status = 'habis' or r.sell_price is null or not r.vis then
      raise exception 'Barang "%" sudah tidak tersedia. Muat ulang halaman.', r.name;
    end if;
    if r.qty is null or r.qty < 1 or r.qty > 99 then raise exception 'Jumlah barang "%" tidak valid.', r.name; end if;
    v_sisa := stok_sisa(r.id);
    if v_sisa is not null and r.qty > v_sisa then
      if v_sisa = 0 then raise exception 'Maaf, "%" sudah habis dipesan.', r.name;
      else raise exception 'Maaf, "%" tinggal % pcs. Kurangi jumlahnya.', r.name, v_sisa; end if;
    end if;
    v_total := v_total + r.qty * r.sell_price;
  end loop;
  if v_total <= 0 then raise exception 'Keranjang tidak valid.'; end if;
  if (select count(*) from jsonb_array_elements(p_items) e join items i on i.id = (e->>'id')::uuid) <> v_n then
    raise exception 'Ada barang yang sudah tidak tersedia. Muat ulang halaman.';
  end if;

  insert into orders (id, shop_id, trip_id, code, secret, name, phone, method, address, note, total, proof_path)
  values (v_id, t.shop_id, t.id, v_code, v_secret, v_nama, v_hp, p_metode, nullif(v_alamat,''), nullif(v_cat,''), v_total, v_path);

  insert into order_items (order_id, shop_id, item_id, code, name, qty, unit_price, variant)
  select v_id, t.shop_id, i.id, i.code, i.name, (e->>'qty')::int, i.sell_price, nullif(left(trim(coalesce(e->>'varian','')), 80), '')
  from jsonb_array_elements(p_items) e join items i on i.id = (e->>'id')::uuid;

  return jsonb_build_object('code', v_code, 'secret', v_secret, 'total', v_total, 'status', 'menunggu_bayar', 'proof_path', v_path);
end $$;

-- 5c) Status pesanan (hanya untuk pemegang kode + kunci rahasia)
create or replace function status_pesanan(p_code text, p_secret text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare o orders; s shops; its jsonb; st text;
begin
  select * into o from orders where code = upper(trim(p_code));
  if not found or o.secret <> coalesce(p_secret, '') then return jsonb_build_object('ada', false); end if;
  select * into s from shops where id = o.shop_id;
  select coalesce(jsonb_agg(jsonb_build_object('nama', name, 'qty', qty, 'harga', unit_price, 'varian', variant) order by name), '[]'::jsonb)
    into its from order_items where order_id = o.id;
  st := case when o.status = 'menunggu_bayar' and o.expires_at <= now() then 'kedaluwarsa' else o.status end;
  return jsonb_build_object('ada', true, 'code', o.code, 'status', st, 'total', o.total, 'nama', o.name, 'metode', o.method,
    'alamat', o.address, 'alasan', o.reject_reason, 'toko', s.name, 'qris', s.qris_path, 'info', s.pesan_info,
    'proof_path', o.proof_path, 'dibuat', o.created_at, 'batas', o.expires_at, 'items', its,
    'profil', jsonb_build_object('qris_nama', left(coalesce(s.profil->>'qris_nama',''), 60), 'wa', left(regexp_replace(coalesce(s.profil->>'wa',''), '\D', '', 'g'), 16), 'warna', case when s.profil->>'warna' in ('hijau','biru','terakota','plum','hitam','teal') then s.profil->>'warna' else 'hijau' end, 'logo', case when s.profil->>'logo' ~ '^[0-9a-f-]{36}/logo-[a-z0-9]+\.webp$' then s.profil->>'logo' else null end),
    'ulasan', (select jsonb_build_object('rating', u.rating, 'status', u.status) from ulasan u where u.order_id = o.id));
end $$;

-- 5d) Setelah bukti terunggah, ubah status menjadi menunggu verifikasi
create or replace function konfirmasi_bukti(p_code text, p_secret text) returns jsonb
language plpgsql security definer set search_path = public, storage as $$
declare o orders;
begin
  select * into o from orders where code = upper(trim(p_code)) for update;
  if not found or o.secret <> coalesce(p_secret, '') then raise exception 'Pesanan tidak ditemukan.'; end if;
  if o.status = 'menunggu_verifikasi' then return jsonb_build_object('status', o.status); end if;
  if o.status <> 'menunggu_bayar' then raise exception 'Pesanan ini sudah tidak bisa diubah.'; end if;
  if o.expires_at <= now() then raise exception 'Batas waktu pembayaran sudah lewat. Buat pesanan baru ya.'; end if;
  if not exists (select 1 from storage.objects where bucket_id = 'bukti-bayar' and name = o.proof_path) then
    raise exception 'Foto bukti bayar belum terunggah. Coba unggah lagi.';
  end if;
  update orders set status = 'menunggu_verifikasi', proof_at = now() where id = o.id;
  return jsonb_build_object('status', 'menunggu_verifikasi');
end $$;

-- 5e) Bukti ditolak: minta jalur unggah baru
create or replace function ulang_bukti(p_code text, p_secret text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o orders; r record; v_path text; v_sisa int;
begin
  select * into o from orders where code = upper(trim(p_code)) for update;
  if not found or o.secret <> coalesce(p_secret, '') then raise exception 'Pesanan tidak ditemukan.'; end if;
  if o.status <> 'ditolak' then raise exception 'Pesanan ini tidak perlu unggah ulang.'; end if;
  for r in select oi.item_id, oi.qty, oi.name from order_items oi where oi.order_id = o.id and oi.item_id is not null loop
    v_sisa := stok_sisa(r.item_id);
    if v_sisa is not null and r.qty > v_sisa then raise exception 'Maaf, "%" sudah habis dipesan orang lain. Buat pesanan baru ya.', r.name; end if;
  end loop;
  v_path := o.shop_id || '/' || o.id || '-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 12) || '.webp';
  update orders set status = 'menunggu_bayar', proof_path = v_path, reject_reason = null, expires_at = now() + interval '12 hours' where id = o.id;
  return jsonb_build_object('status', 'menunggu_bayar', 'proof_path', v_path);
end $$;

-- 5f) Pelanggan membatalkan sebelum membayar
create or replace function batalkan_pesanan_publik(p_code text, p_secret text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  select * into o from orders where code = upper(trim(p_code)) for update;
  if not found or o.secret <> coalesce(p_secret, '') then raise exception 'Pesanan tidak ditemukan.'; end if;
  if o.status not in ('menunggu_bayar','ditolak') then raise exception 'Pesanan ini sudah tidak bisa dibatalkan.'; end if;
  update orders set status = 'batal' where id = o.id;
  return jsonb_build_object('status', 'batal');
end $$;

-- Ulasan: hanya pemegang pesanan Lunas, satu kali per pesanan, tanpa tautan, menunggu persetujuan toko
create or replace function kirim_ulasan(p_code text, p_secret text, p_rating int, p_teks text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o orders; w text[]; v_nama text; v_teks text;
begin
  select * into o from orders where code = upper(trim(p_code)) for update;
  if not found or o.secret <> coalesce(p_secret, '') then raise exception 'Pesanan tidak ditemukan.'; end if;
  if o.status <> 'lunas' then raise exception 'Ulasan bisa ditulis setelah pesananmu lunas.'; end if;
  if p_rating is null or p_rating < 1 or p_rating > 5 then raise exception 'Pilih jumlah bintang dulu.'; end if;
  if exists (select 1 from ulasan where order_id = o.id) then raise exception 'Kamu sudah memberi ulasan untuk pesanan ini.'; end if;
  v_teks := left(regexp_replace(trim(coalesce(p_teks, '')), '[[:cntrl:]]+', ' ', 'g'), 240);
  if v_teks ~* '(https?:|www\.|\.com|\.id\y|\.net|wa\.me|@[a-z0-9_]{3,})' then raise exception 'Ulasan tidak boleh berisi tautan atau akun.'; end if;
  w := regexp_split_to_array(trim(o.name), '\s+');
  v_nama := initcap(left(w[1], 20)) || case when array_length(w, 1) > 1 then ' ' || upper(left(w[2], 1)) || '.' else '' end;
  insert into ulasan (shop_id, order_id, nama, rating, teks) values (o.shop_id, o.id, v_nama, p_rating, nullif(v_teks, ''));
  return jsonb_build_object('status', 'menunggu');
end $$;
grant execute on function kirim_ulasan(text,text,int,text) to anon, authenticated;

-- Cari pesanan di HP lain / setelah data browser terhapus: kode order + nomor WA yang sama.
-- Salah tebak diperlambat supaya tidak bisa ditebak-tebak.
create or replace function cari_pesanan(p_code text, p_wa text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  select * into o from orders where code = upper(trim(p_code));
  if not found or o.phone <> norm_hp(p_wa) then
    perform pg_sleep(0.6);
    return jsonb_build_object('ada', false);
  end if;
  return jsonb_build_object('ada', true, 'code', o.code, 'secret', o.secret);
end $$;
grant execute on function cari_pesanan(text,text) to anon, authenticated;

-- Izin unggah: hanya ke jalur milik pesanan yang masih menunggu bukti
create or replace function bisa_unggah(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from orders o where o.proof_path = p_name and o.status = 'menunggu_bayar' and o.expires_at > now());
$$;

grant execute on function katalog_publik(text) to anon, authenticated;
grant execute on function buat_pesanan_publik(text,text,text,text,text,text,jsonb) to anon, authenticated;
grant execute on function status_pesanan(text,text) to anon, authenticated;
grant execute on function konfirmasi_bukti(text,text) to anon, authenticated;
grant execute on function ulang_bukti(text,text) to anon, authenticated;
grant execute on function batalkan_pesanan_publik(text,text) to anon, authenticated;
grant execute on function bisa_unggah(text) to anon, authenticated;

-- ============================================================
-- 6) Fungsi untuk tim toko (aplikasi)
-- ============================================================

-- Buka atau tutup pemesanan untuk satu trip. Mengembalikan kode tautan.
create or replace function atur_trip_publik(p_trip uuid, p_buka boolean) returns text
language plpgsql security definer set search_path = public as $$
declare t trips; v_code text; v_alpha constant text := 'abcdefghjkmnpqrstuvwxyz23456789'; v_try int := 0;
begin
  select * into t from trips where id = p_trip;
  if not found then raise exception 'Trip tidak ditemukan'; end if;
  if not has_role(t.shop_id, array['owner']::member_role[]) then raise exception 'Hanya pemilik yang boleh mengatur ini'; end if;
  v_code := t.public_code;
  if v_code is null then
    loop
      v_try := v_try + 1;
      v_code := (select string_agg(substr(v_alpha, 1 + floor(random() * length(v_alpha))::int, 1), '') from generate_series(1, 8));
      exit when not exists (select 1 from trips where public_code = upper(v_code)) or v_try > 20;
    end loop;
    v_code := upper(v_code);
  end if;
  update trips set public_code = v_code, public_open = p_buka where id = p_trip;
  return v_code;
end $$;

-- Verifikasi: Lunas atau Tolak. Lunas membuat pelanggan, baris pesanan (langsung boleh dibelanjakan), dan catatan pembayaran.
create or replace function verifikasi_pesanan(p_order uuid, p_ok boolean, p_alasan text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o orders; cid uuid; cphone text; v_name text; oi record; v_code text;
begin
  select * into o from orders where id = p_order for update;
  if not found then raise exception 'Pesanan tidak ditemukan'; end if;
  if not has_role(o.shop_id, array['owner','pencatat']::member_role[]) then raise exception 'Kamu tidak punya izin untuk ini'; end if;
  if o.status <> 'menunggu_verifikasi' then raise exception 'Pesanan ini sudah diproses (%)', o.status; end if;

  if not p_ok then
    update orders set status = 'ditolak', verified_by = auth.uid(), verified_at = now(),
           reject_reason = left(coalesce(nullif(trim(p_alasan), ''), 'Bukti bayar belum sesuai. Unggah ulang ya.'), 200)
     where id = o.id;
    return jsonb_build_object('status', 'ditolak');
  end if;

  -- cari pelanggan: nomor WA sama, atau nama sama
  select id into cid from customers where shop_id = o.shop_id and norm_hp(phone) = o.phone limit 1;
  if cid is null then
    select id, phone into cid, cphone from customers where shop_id = o.shop_id and lower(name) = lower(o.name) limit 1;
    if cid is not null and coalesce(cphone, '') <> '' and norm_hp(cphone) <> o.phone then cid := null; end if;
    if cid is not null and coalesce(cphone, '') = '' then update customers set phone = o.phone where id = cid; end if;
  end if;
  if cid is null then
    v_name := o.name;
    if exists (select 1 from customers where shop_id = o.shop_id and lower(name) = lower(v_name)) then
      v_name := o.name || ' (' || right(o.phone, 4) || ')';
    end if;
    insert into customers (shop_id, name, phone) values (o.shop_id, v_name, o.phone)
      on conflict (shop_id, name) do nothing;
    select id into cid from customers where shop_id = o.shop_id and name = v_name;
  end if;

  for oi in select * from order_items where order_id = o.id loop
    select coalesce((select code from items where id = oi.item_id), oi.code) into v_code;
    insert into order_lines (shop_id, trip_id, customer_id, code, qty, source, import_hash, released)
    values (o.shop_id, o.trip_id, cid, v_code, oi.qty, 'mandiri', 'mdr:' || oi.id, true)
    on conflict (shop_id, import_hash) do nothing;
  end loop;

  insert into payments (shop_id, trip_id, customer_id, amount, note)
  values (o.shop_id, o.trip_id, cid, o.total, 'QRIS ' || o.code);

  update orders set status = 'lunas', customer_id = cid, verified_by = auth.uid(), verified_at = now() where id = o.id;
  return jsonb_build_object('status', 'lunas', 'customer_id', cid);
end $$;

-- Catatan varian per barang untuk petugas belanja (tanpa nama atau nomor pelanggan)
create or replace function catatan_belanja(p_trip uuid) returns table (item_id uuid, catatan text)
language sql stable security definer set search_path = public as $$
  select oi.item_id, string_agg(oi.qty || '× ' || oi.variant, ', ' order by oi.variant)
  from order_items oi join orders o on o.id = oi.order_id
  where o.trip_id = p_trip and o.status = 'lunas' and oi.item_id is not null and coalesce(oi.variant, '') <> ''
    and is_member(o.shop_id)
  group by oi.item_id;
$$;

-- Bukti bayar lama: daftar untuk dihapus dari storage (hemat ruang). Pemilik saja.
create or replace function bukti_lama(p_shop uuid, p_hari int default 60) returns table (id uuid, path text)
language sql stable security definer set search_path = public as $$
  select o.id, o.proof_path from orders o
  where o.shop_id = p_shop and has_role(p_shop, array['owner']::member_role[])
    and o.proof_path is not null and not o.proof_deleted
    and ((o.status = 'lunas' and o.verified_at < now() - make_interval(days => p_hari))
      or (o.status in ('batal','ditolak','menunggu_bayar') and o.created_at < now() - make_interval(days => 7)))
  limit 500;
$$;
create or replace function bukti_dihapus(p_shop uuid, p_ids uuid[]) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not has_role(p_shop, array['owner']::member_role[]) then raise exception 'Hanya pemilik'; end if;
  update orders set proof_deleted = true where shop_id = p_shop and id = any(p_ids);
end $$;

revoke all on function atur_trip_publik(uuid,boolean) from public, anon;
revoke all on function verifikasi_pesanan(uuid,boolean,text) from public, anon;
revoke all on function catatan_belanja(uuid) from public, anon;
revoke all on function bukti_lama(uuid,int) from public, anon;
revoke all on function bukti_dihapus(uuid,uuid[]) from public, anon;
grant execute on function atur_trip_publik(uuid,boolean) to authenticated;
grant execute on function verifikasi_pesanan(uuid,boolean,text) to authenticated;
grant execute on function catatan_belanja(uuid) to authenticated;
grant execute on function bukti_lama(uuid,int) to authenticated;
grant execute on function bukti_dihapus(uuid,uuid[]) to authenticated;

-- ============================================================
-- 7) Storage: foto barang + QRIS (publik, hemat), bukti bayar (privat)
-- ============================================================
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
  ('publik', 'publik', true, 524288, array['image/webp','image/jpeg','image/png']),
  ('bukti-bayar', 'bukti-bayar', false, 524288, array['image/webp','image/jpeg','image/png'])
on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- publik: tim toko mengelola berkas di folder tokonya sendiri (<shop_id>/...). Membaca lewat URL publik.
drop policy if exists publik_ins on storage.objects;
create policy publik_ins on storage.objects for insert to authenticated
  with check (bucket_id = 'publik' and (select has_role(folder_shop(name), array['owner','pencatat']::member_role[])));
drop policy if exists publik_upd on storage.objects;
create policy publik_upd on storage.objects for update to authenticated
  using (bucket_id = 'publik' and (select has_role(folder_shop(name), array['owner','pencatat']::member_role[])));
drop policy if exists publik_del on storage.objects;
create policy publik_del on storage.objects for delete to authenticated
  using (bucket_id = 'publik' and (select has_role(folder_shop(name), array['owner','pencatat']::member_role[])));

-- bukti-bayar: pengunjung hanya boleh MENGUNGGAH ke jalur pesanannya; membaca hanya tim toko.
drop policy if exists bukti_ins on storage.objects;
create policy bukti_ins on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'bukti-bayar' and bisa_unggah(name));
drop policy if exists bukti_sel on storage.objects;
create policy bukti_sel on storage.objects for select to authenticated
  using (bucket_id = 'bukti-bayar' and (select has_role(folder_shop(name), array['owner','pencatat']::member_role[])));
drop policy if exists bukti_del on storage.objects;
create policy bukti_del on storage.objects for delete to authenticated
  using (bucket_id = 'bukti-bayar' and (select has_role(folder_shop(name), array['owner']::member_role[])));

-- ============================================================
-- 8) Realtime: antrean verifikasi muncul tanpa muat ulang
-- ============================================================
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'orders') then
    alter publication supabase_realtime add table public.orders;
  end if;
end $$;


-- ============================================================
-- 8) Pemakaian penyimpanan + indeks rapi (batas paket gratis)
-- ============================================================
create index if not exists orders_customer_idx on orders (customer_id);
create index if not exists orders_verified_by_idx on orders (verified_by);
do $$ begin
  if to_regclass('public.item_purchases') is not null then
    execute 'create index if not exists item_purchases_buyer_idx on item_purchases (buyer_id)';
  end if;
  if to_regclass('public.order_lines_customer_idx') is not null and to_regclass('public.order_lines_customer_id_idx') is not null then
    execute 'drop index public.order_lines_customer_idx';
  end if;
end $$;

create or replace function pemakaian_toko(p_shop uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(p_shop, array['owner']::member_role[]) then raise exception 'Hanya pemilik'; end if;
  return jsonb_build_object(
    'db', pg_database_size(current_database()),
    'file', coalesce((select sum((metadata->>'size')::bigint) from storage.objects), 0),
    'jml_file', (select count(*) from storage.objects));
end $$;
revoke all on function pemakaian_toko(uuid) from public, anon;
grant execute on function pemakaian_toko(uuid) to authenticated;

analyze orders; analyze order_items;
notify pgrst, 'reload schema';

-- ============================================================
-- 9) Pengetatan hak akses (aman dijalankan berulang; taruh PALING AKHIR)
--    Baris "grant execute on all functions" di atas membuka semua fungsi untuk
--    pengguna yang sudah login. Bagian ini menutup lagi yang tidak seharusnya.
-- ============================================================
-- Hanya pemilik sistem (lewat SQL Editor) yang boleh membuat toko untuk orang lain.
do $$ begin
  if to_regprocedure('public.admin_buat_toko(text,text)') is not null then
    execute 'revoke all on function public.admin_buat_toko(text, text) from public, anon, authenticated';
  end if;
end $$;
-- Kunci bot tersimpan di sini; tabelnya tidak perlu terlihat lewat API sama sekali.
do $$ begin
  if to_regclass('public.bot_config') is not null then
    execute 'revoke all on table public.bot_config from anon, authenticated';
  end if;
end $$;
-- Fungsi pemicu dijalankan otomatis oleh database, tidak perlu bisa dipanggil lewat API.
do $$ declare r record; begin
  for r in select p.oid::regprocedure as f from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public'
             and (p.proname like 'trg\_%' or p.proname in ('auto_toko_pemilik','items_guard','items_set_sell_price','pricing_changed','rls_auto_enable'))
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.f);
  end loop;
end $$;
-- Fungsi bantu: kunci jalur pencarian supaya tidak bisa dibelokkan.
do $$ declare r record; begin
  for r in select p.oid::regprocedure as f from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('fmt_rp','norm_hp','folder_shop')
  loop
    execute format('alter function %s set search_path = public, pg_temp', r.f);
  end loop;
end $$;
notify pgrst, 'reload schema';
