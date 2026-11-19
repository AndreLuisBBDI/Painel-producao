-- ============================================================
-- Painel de Produção — pedidos do Protheus (planilha "RELATÓRIO 0101")
-- ============================================================
--
-- A planilha do Google é atualizada de hora em hora a partir do Protheus.
-- O banco a baixa sozinho (pg_cron, minuto 20 de cada hora), compara item
-- a item com o que já tinha e guarda:
--
--   painel_pedido_item    a foto atual de cada item (filial|pedido|item);
--                         item que some da planilha NÃO é apagado: fica
--                         com presente=false e a data em que saiu;
--   painel_pedido_acomp   o que a equipe anota (demanda vinculada,
--                         justificativa do bloqueio, responsável) — tabela
--                         separada, então nenhuma sincronização apaga;
--   painel_pedido_evento  novo / alterado / saiu / voltou / acompanhamento,
--                         com o antes e o depois;
--   painel_pedido_sync    cada execução: deu certo? quantos? qual erro?
--
-- O endereço da planilha NÃO fica neste arquivo (o repositório é público).
-- Ele é gravado uma vez, à mão, em painel_pedido_config:
--   insert into public.painel_pedido_config (chave, valor)
--   values ('url_planilha', 'https://docs.google.com/spreadsheets/d/<ID>/export?format=csv&gid=<GID>')
--   on conflict (chave) do update set valor = excluded.valor;
--
-- O STATUS da planilha é guardado como veio: "Não produzir" não é
-- "liberado", e "Avisado" não é "produzido". Produção concluída é dita
-- pela demanda vinculada, nunca pela planilha.
--
-- Depende do 10_usuarios_permissoes.sql. Idempotente.

create extension if not exists http with schema extensions;

-- ----------------------------------------------------------- configuração
create table if not exists public.painel_pedido_config (
  chave text primary key,
  valor text not null
);
alter table public.painel_pedido_config enable row level security;
revoke all on public.painel_pedido_config from public, anon, authenticated;   -- sem política: só o banco lê

-- ------------------------------------------------------------------ itens
create table if not exists public.painel_pedido_item (
  chave               text primary key,          -- filial|pedido|item
  filial              text not null,
  pedido              text not null,
  item                text not null,
  cliente             text,
  produto             text,
  qt_liberada         numeric,
  est_eq01            numeric,
  est_eq98            numeric,
  est_bb01            numeric,
  status_origem       text,
  transporte          text,
  tipo_op             text,
  data_entrega        date,
  data_lib_financeiro date,
  dt_lib_fin          date,
  hr_lib_fin          text,
  dt_lib_est          date,
  hr_lib_est          text,
  dt_cadastro         date,
  bruto               jsonb,
  hash                text,
  hash_rel            text,
  problemas           text[] not null default '{}',
  primeiro_visto      timestamptz not null default now(),
  ultimo_visto        timestamptz not null default now(),
  alterado_em         timestamptz,
  presente            boolean not null default true,
  sumiu_em            timestamptz
);
create index if not exists painel_pedido_item_pedido on public.painel_pedido_item (pedido);

create table if not exists public.painel_pedido_acomp (
  chave                  text primary key references public.painel_pedido_item(chave) on delete restrict,
  demanda_id             text,
  justificativa_bloqueio text,
  responsavel            text,
  observacao             text,
  atualizado_por         text,
  atualizado_em          timestamptz not null default now()
);
create index if not exists painel_pedido_acomp_demanda on public.painel_pedido_acomp (demanda_id);

create table if not exists public.painel_pedido_evento (
  id        bigserial primary key,
  chave     text not null,
  tipo      text not null,                       -- novo | alterado | sumiu | voltou | acomp
  antes     jsonb,
  depois    jsonb,
  quem      text,
  criado_em timestamptz not null default now()
);
create index if not exists painel_pedido_evento_chave on public.painel_pedido_evento (chave, criado_em desc);

create table if not exists public.painel_pedido_sync (
  id                   bigserial primary key,
  inicio               timestamptz not null default now(),
  fim                  timestamptz,
  ok                   boolean,
  origem               text,
  linhas               int,
  novos                int,
  alterados            int,
  sumidos              int,
  voltaram             int,
  avisos               text[],
  erro                 text,
  atualizacao_planilha timestamptz
);
create index if not exists painel_pedido_sync_recente on public.painel_pedido_sync (inicio desc);

alter table public.painel_pedido_item   enable row level security;
alter table public.painel_pedido_acomp  enable row level security;
alter table public.painel_pedido_evento enable row level security;
alter table public.painel_pedido_sync   enable row level security;
revoke all on public.painel_pedido_item, public.painel_pedido_acomp, public.painel_pedido_evento,
              public.painel_pedido_sync from public, anon, authenticated;
grant select on public.painel_pedido_item, public.painel_pedido_acomp, public.painel_pedido_evento,
                public.painel_pedido_sync to authenticated;

drop policy if exists painel_pedido_item_ler on public.painel_pedido_item;
create policy painel_pedido_item_ler on public.painel_pedido_item for select to authenticated using (public.painel_ativo());
drop policy if exists painel_pedido_acomp_ler on public.painel_pedido_acomp;
create policy painel_pedido_acomp_ler on public.painel_pedido_acomp for select to authenticated using (public.painel_ativo());
drop policy if exists painel_pedido_evento_ler on public.painel_pedido_evento;
create policy painel_pedido_evento_ler on public.painel_pedido_evento for select to authenticated using (public.painel_ativo());
drop policy if exists painel_pedido_sync_ler on public.painel_pedido_sync;
create policy painel_pedido_sync_ler on public.painel_pedido_sync for select to authenticated using (public.painel_ativo());

-- ---------------------------------------------- quem cuida dos pedidos
-- Quem tem a demanda "Relatório dos pedidos trancados RS" no cadastro da
-- equipe (Configurações). Sem ninguém lá, os avisos vão para a líder.
create or replace function public.painel_responsaveis_pedidos() returns setof uuid
language sql stable security definer set search_path = '' as $$
  with resp as (
    select distinct u.user_id
      from public.painel_producao p
      cross join lateral jsonb_array_elements(coalesce(p.dados->'equipe','[]'::jsonb)) e
      join public.painel_usuario u on u.ativo and public.painel_mesma_pessoa(e->>'nome', u.nome)
     where p.id = 'principal'
       and coalesce(e->>'ativo','true') <> 'false'
       and lower(coalesce(e->>'demandas','')) like '%pedidos trancados%'
  )
  select user_id from resp
  union
  select u.user_id from public.painel_usuario u
   where u.papel = 'lider' and u.ativo and not exists (select 1 from resp)
$$;
revoke execute on function public.painel_responsaveis_pedidos() from public, anon, authenticated;

create or replace function public.painel_notificar_pedidos(p_extra_nome text, p_tipo text, p_titulo text,
  p_texto text, p_chave text) returns void
language sql volatile security definer set search_path = '' as $$
  insert into public.painel_notificacao (destinatario, tipo, titulo, texto, link, chave)
  select d, left(p_tipo,40), left(p_titulo,160), left(p_texto,2000), 'pedidos', left(p_chave,200)
    from (select x as d from public.painel_responsaveis_pedidos() x
          union
          select u.user_id from public.painel_usuario u
           where p_extra_nome is not null and u.ativo and public.painel_mesma_pessoa(p_extra_nome, u.nome)) s
  on conflict (destinatario, chave) do nothing
$$;
revoke execute on function public.painel_notificar_pedidos(text,text,text,text,text) from public, anon, authenticated;

-- ------------------------------------------------------ leitura do CSV
-- Um campo é "entre aspas" (aspas duplas dobradas dentro) ou nu; depois
-- dele vem vírgula (próximo campo) ou quebra de linha (próxima linha).
create or replace function public.painel_csv(p text) returns table (n int, campos text[])
language sql immutable set search_path = '' as $$
  with m as (
    select x.r, x.ord
      from regexp_matches(p, '(?:"((?:[^"]|"")*)"|([^,\r\n"]*))(,|\r\n|\n|\r|$)', 'g') with ordinality as x(r, ord)
  ), c as (
    select ord,
           case when r[1] is not null then replace(r[1], '""', '"') else r[2] end as v,
           1 + coalesce(sum(case when r[3] <> ',' then 1 else 0 end)
                 over (order by ord rows between unbounded preceding and 1 preceding), 0) as linha
      from m
  )
  select linha::int, array_agg(v order by ord) from c
   group by linha
  having bool_or(coalesce(v,'') <> '')
   order by linha
$$;

-- número em formato brasileiro ou não; null se não for número
create or replace function public.painel_num(p text) returns numeric
language plpgsql immutable set search_path = '' as $$
declare s text := trim(coalesce(p,''));
begin
  if s = '' then return null; end if;
  if s ~ ',' then s := replace(replace(s, '.', ''), ',', '.');
  elsif s ~ '^-?\d{1,3}(\.\d{3})+$' then s := replace(s, '.', '');
  end if;
  return s::numeric;
exception when others then return null;
end $$;

create or replace function public.painel_num_problema(p_nome text, p text) returns text
language sql immutable set search_path = '' as $$
  select case
    when trim(coalesce(p,'')) = '' then null
    when trim(p) like '#%' then p_nome || ' com erro na planilha (' || left(trim(p),20) || ')'
    when public.painel_num(p) is null then p_nome || ' inválido (' || left(trim(p),20) || ')'
    when public.painel_num(p) < 0 then p_nome || ' negativo (' || trim(p) || ')'
  end
$$;

-- dd/mm/aaaa, aaaa-mm-dd ou número de série do Excel
create or replace function public.painel_data(p text) returns date
language plpgsql immutable set search_path = '' as $$
declare s text := trim(coalesce(p,''));
begin
  if s = '' then return null; end if;
  if s ~ '^\d{1,2}/\d{1,2}/\d{4}$' then
    if split_part(s,'/',1)::int not between 1 and 31 or split_part(s,'/',2)::int not between 1 and 12 then return null; end if;
    return make_date(split_part(s,'/',3)::int, split_part(s,'/',2)::int, split_part(s,'/',1)::int);
  end if;
  if s ~ '^\d{4}-\d{2}-\d{2}' then return left(s,10)::date; end if;
  if s ~ '^\d{5}(\.\d+)?$' then return date '1899-12-30' + floor(s::numeric)::int; end if;
  return null;
exception when others then return null;
end $$;

create or replace function public.painel_data_problema(p_nome text, p text) returns text
language sql immutable set search_path = '' as $$
  select case
    when trim(coalesce(p,'')) = '' then null
    when trim(p) like '#%' then p_nome || ' com erro na planilha (' || left(trim(p),20) || ')'
    when public.painel_data(p) is null then p_nome || ' inválida (' || left(trim(p),20) || ')'
  end
$$;

-- ------------------------------------------------------- sincronização
create or replace function public.painel_pedidos_sincronizar(p_origem text default 'cron', p_timeout_ms int default 20000)
returns jsonb
language plpgsql volatile security definer
-- "extensions" no caminho: o http_get de algumas versões chama http() sem esquema
set search_path = extensions, pg_temp
as $$
declare
  v_sync bigint; v_url text; v_resp extensions.http_response; v_loc text; v_i int;
  v_cab text[]; r record; c text[];
  -- posições das colunas (o nome é comparado com maiúsculas: a planilha
  -- tem "PEDIDOS"/"Pedido" e "CLIENTE"/"Cliente" em blocos diferentes)
  k_pedidos int; k_cliente_e int; k_produto_e int; k_qt_e int; k_eq01 int; k_eq98 int; k_bb01 int;
  k_transp_e int; k_status int; k_datalib int;
  k_filial int; k_pedido int; k_item int; k_cliente_d int; k_produto_d int; k_qt_d int;
  k_esteq01 int; k_esteq98 int; k_estfd01 int; k_entrega int; k_transp_d int; k_tipoop int;
  k_dtcad int; k_dtlibfin int; k_hrlibfin int; k_dtlibest int; k_hrlibest int;
  v_atual_txt text; v_atual timestamptz;
  v_primeira boolean; v_linhas int := 0; v_novos int := 0; v_alt int := 0; v_sum int := 0; v_volt int := 0;
  v_vistos text[] := '{}'; v_avisos text[] := '{}';
  v_old public.painel_pedido_item; v_existe boolean;
  v_filial text; v_pedido text; v_item text; v_chave text; v_prob text[];
  v_cliente text; v_produto text; v_status text; v_transp text;
  v_qt_t text; v_eq01_t text; v_eq98_t text; v_bb01_t text;
  v_rel jsonb; v_rel_old jsonb; v_hash text; v_hash_rel text; v_bruto jsonb; v_acomp public.painel_pedido_acomp;
  v_err text; s record;
begin
  delete from public.painel_pedido_sync where inicio < now() - interval '90 days';
  insert into public.painel_pedido_sync (origem) values (left(coalesce(p_origem,'?'),20)) returning id into v_sync;
  v_primeira := not exists (select 1 from public.painel_pedido_item);

  begin
    select valor into v_url from public.painel_pedido_config where chave = 'url_planilha';
    if coalesce(v_url,'') = '' then
      raise exception 'Endereço da planilha não configurado (painel_pedido_config.url_planilha).';
    end if;
    begin
      perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', p_timeout_ms::text);
    exception when others then null;
    end;
    -- o export do Google responde 307 para outro endereço: segue à mão
    for v_i in 1..4 loop
      v_resp := extensions.http_get(v_url);
      exit when v_resp.status not in (301,302,303,307,308);
      v_loc := null;
      select h.value into v_loc from unnest(v_resp.headers) h where lower(h.field) = 'location' limit 1;
      exit when v_loc is null;
      v_url := v_loc;
    end loop;
    if v_resp.status <> 200 then raise exception 'A planilha respondeu HTTP %.', v_resp.status; end if;
    if coalesce(v_resp.content_type,'') ilike '%html%'
       or ltrim(left(coalesce(v_resp.content,''), 300)) ilike '<!doctype%'
       or ltrim(left(coalesce(v_resp.content,''), 300)) ilike '<html%' then
      raise exception 'A planilha deixou de ser pública (o Google devolveu uma página, não o CSV). Reabra o compartilhamento "qualquer pessoa com o link pode ver".';
    end if;

    for r in select * from public.painel_csv(v_resp.content) order by n loop
      c := r.campos;
      if v_cab is null then
        v_cab := c;
        k_pedidos := array_position(v_cab, 'PEDIDOS');      k_cliente_e := array_position(v_cab, 'CLIENTE');
        k_produto_e := array_position(v_cab, 'PRODUTO');    k_qt_e := array_position(v_cab, 'QT LIBERADA');
        k_eq01 := array_position(v_cab, 'EQUIPA 01');       k_eq98 := array_position(v_cab, 'EQUIPA 98');
        k_bb01 := array_position(v_cab, 'BBATERIAS 01');    k_transp_e := array_position(v_cab, 'TRANSPORTE');
        k_status := array_position(v_cab, 'STATUS');        k_datalib := array_position(v_cab, 'Data lib financeiro');
        k_filial := array_position(v_cab, 'Filial');        k_pedido := array_position(v_cab, 'Pedido');
        k_item := array_position(v_cab, 'Item');            k_cliente_d := array_position(v_cab, 'Cliente');
        k_produto_d := array_position(v_cab, 'Produto');    k_qt_d := array_position(v_cab, 'Qt Liberada');
        k_esteq01 := array_position(v_cab, 'EST-EQ-01');    k_esteq98 := array_position(v_cab, 'EST-EQ-98');
        k_estfd01 := array_position(v_cab, 'EST-FD-01');    k_entrega := array_position(v_cab, 'Data Entrega');
        k_transp_d := array_position(v_cab, 'Transporte');  k_tipoop := array_position(v_cab, 'Tipo OP');
        k_dtcad := array_position(v_cab, 'Dt Cadastro');    k_dtlibfin := array_position(v_cab, 'Dt. Lib. Fin');
        k_hrlibfin := array_position(v_cab, 'Hr. Lib. Fin'); k_dtlibest := array_position(v_cab, 'Dt. Lib. Est');
        k_hrlibest := array_position(v_cab, 'Hr. Lib. Est');
        if k_pedido is null or k_item is null then
          raise exception 'O cabeçalho da planilha mudou: não achei as colunas "Pedido" e "Item".';
        end if;
        select h into v_atual_txt from unnest(v_cab) h where h like 'ATUALIZA%' limit 1;
        begin
          v_atual := to_timestamp(trim(substr(v_atual_txt, position(':' in v_atual_txt) + 1)), 'DD/MM/YYYY HH24:MI:SS')::timestamp
                     at time zone 'America/Sao_Paulo';
        exception when others then v_atual := null;
        end;
        continue;
      end if;

      v_pedido := coalesce(nullif(trim(c[k_pedido]),''), nullif(trim(c[k_pedidos]),''));
      continue when v_pedido is null;                 -- linha sem pedido (rodapé, total): ignora
      v_linhas := v_linhas + 1;
      v_item := nullif(trim(c[k_item]),'');
      if v_item is null then
        v_avisos := v_avisos || ('Pedido ' || v_pedido || ' sem número de item: linha ignorada');
        continue;
      end if;
      v_filial := coalesce(nullif(split_part(trim(coalesce(c[k_filial],'')), '-', 1), ''), '0101');
      v_chave := v_filial || '|' || v_pedido || '|' || v_item;
      if v_chave = any(v_vistos) then
        v_avisos := v_avisos || ('Item repetido na planilha: ' || v_chave || ' (ficou o primeiro)');
        continue;
      end if;
      v_vistos := v_vistos || v_chave;

      v_cliente := coalesce(nullif(trim(c[k_cliente_e]),''), nullif(trim(c[k_cliente_d]),''));
      v_produto := coalesce(nullif(trim(c[k_produto_e]),''), nullif(trim(c[k_produto_d]),''));
      v_status  := nullif(trim(c[k_status]),'');
      v_transp  := coalesce(nullif(trim(c[k_transp_e]),''), nullif(trim(c[k_transp_d]),''));
      v_qt_t    := coalesce(nullif(trim(c[k_qt_e]),''), nullif(trim(c[k_qt_d]),''));
      v_eq01_t  := coalesce(nullif(trim(c[k_eq01]),''), nullif(trim(c[k_esteq01]),''));
      v_eq98_t  := coalesce(nullif(trim(c[k_eq98]),''), nullif(trim(c[k_esteq98]),''));
      v_bb01_t  := coalesce(nullif(trim(c[k_bb01]),''), nullif(trim(c[k_estfd01]),''));

      v_prob := array_remove(array[
        case when nullif(trim(c[k_pedidos]),'') is not null and trim(c[k_pedidos]) <> v_pedido
             then 'blocos da planilha desalinhados (PEDIDOS ' || trim(c[k_pedidos]) || ' x Pedido ' || v_pedido || ')' end,
        case when v_produto is null then 'sem produto' end,
        case when v_status is null then 'sem status' end,
        public.painel_num_problema('Qt liberada', v_qt_t),
        public.painel_num_problema('Estoque EQUIPA 01', v_eq01_t),
        public.painel_num_problema('Estoque EQUIPA 98', v_eq98_t),
        public.painel_num_problema('Estoque BBATERIAS 01', v_bb01_t),
        public.painel_data_problema('Data de entrega', c[k_entrega]),
        public.painel_data_problema('Data lib. financeiro', c[k_dtlibfin]),
        public.painel_data_problema('Data lib. estoque', c[k_dtlibest])
      ], null);

      v_rel := jsonb_build_object('status', v_status, 'qt', public.painel_num(v_qt_t), 'transporte', v_transp,
        'cliente', v_cliente, 'produto', v_produto, 'dt_lib_fin', public.painel_data(c[k_dtlibfin]),
        'dt_lib_est', public.painel_data(c[k_dtlibest]), 'data_entrega', public.painel_data(c[k_entrega]));
      v_hash_rel := md5(v_rel::text);
      v_hash := md5(array_to_string(c, '|', ''));
      select jsonb_object_agg(u.h, u.v) into v_bruto
        from unnest(v_cab, c) as u(h, v) where coalesce(u.h,'') <> '' and coalesce(u.v,'') <> '';

      select * into v_old from public.painel_pedido_item where chave = v_chave;
      v_existe := found;

      insert into public.painel_pedido_item as t (chave, filial, pedido, item, cliente, produto, qt_liberada,
        est_eq01, est_eq98, est_bb01, status_origem, transporte, tipo_op, data_entrega, data_lib_financeiro,
        dt_lib_fin, hr_lib_fin, dt_lib_est, hr_lib_est, dt_cadastro, bruto, hash, hash_rel, problemas,
        ultimo_visto, alterado_em, presente, sumiu_em)
      values (v_chave, v_filial, v_pedido, v_item, v_cliente, v_produto, public.painel_num(v_qt_t),
        public.painel_num(v_eq01_t), public.painel_num(v_eq98_t), public.painel_num(v_bb01_t), v_status, v_transp,
        nullif(trim(c[k_tipoop]),''), public.painel_data(c[k_entrega]), public.painel_data(c[k_datalib]),
        public.painel_data(c[k_dtlibfin]), nullif(trim(c[k_hrlibfin]),''), public.painel_data(c[k_dtlibest]),
        nullif(trim(c[k_hrlibest]),''), public.painel_data(c[k_dtcad]), v_bruto, v_hash, v_hash_rel, v_prob,
        now(), null, true, null)
      on conflict (chave) do update set
        filial = excluded.filial, pedido = excluded.pedido, item = excluded.item, cliente = excluded.cliente,
        produto = excluded.produto, qt_liberada = excluded.qt_liberada, est_eq01 = excluded.est_eq01,
        est_eq98 = excluded.est_eq98, est_bb01 = excluded.est_bb01, status_origem = excluded.status_origem,
        transporte = excluded.transporte, tipo_op = excluded.tipo_op, data_entrega = excluded.data_entrega,
        data_lib_financeiro = excluded.data_lib_financeiro, dt_lib_fin = excluded.dt_lib_fin,
        hr_lib_fin = excluded.hr_lib_fin, dt_lib_est = excluded.dt_lib_est, hr_lib_est = excluded.hr_lib_est,
        dt_cadastro = excluded.dt_cadastro, bruto = excluded.bruto, hash = excluded.hash,
        hash_rel = excluded.hash_rel, problemas = excluded.problemas, ultimo_visto = now(),
        alterado_em = case when t.hash is distinct from excluded.hash then now() else t.alterado_em end,
        presente = true, sumiu_em = null;

      if not v_existe then
        v_novos := v_novos + 1;
        insert into public.painel_pedido_evento (chave, tipo, depois) values (v_chave, 'novo', v_rel);
        if not v_primeira and lower(coalesce(v_status,'')) = 'produzir' then
          perform public.painel_notificar_pedidos(null, 'pedido', 'Produto para produzir: ' || coalesce(v_produto,'?'),
            'Pedido ' || v_pedido || ' item ' || v_item || ' — ' || coalesce(v_qt_t,'?') || ' un — transporte ' || coalesce(v_transp,'—'),
            'produzir:' || v_chave);
        end if;
      else
        if not v_old.presente then
          v_volt := v_volt + 1;
          insert into public.painel_pedido_evento (chave, tipo, depois) values (v_chave, 'voltou', v_rel);
        end if;
        if v_old.hash_rel is distinct from v_hash_rel then
          v_alt := v_alt + 1;
          v_rel_old := jsonb_build_object('status', v_old.status_origem, 'qt', v_old.qt_liberada,
            'transporte', v_old.transporte, 'cliente', v_old.cliente, 'produto', v_old.produto,
            'dt_lib_fin', v_old.dt_lib_fin, 'dt_lib_est', v_old.dt_lib_est, 'data_entrega', v_old.data_entrega);
          insert into public.painel_pedido_evento (chave, tipo, antes, depois) values (v_chave, 'alterado', v_rel_old, v_rel);
          select * into v_acomp from public.painel_pedido_acomp where chave = v_chave;
          if lower(coalesce(v_status,'')) = 'produzir' and lower(coalesce(v_old.status_origem,'')) <> 'produzir' then
            perform public.painel_notificar_pedidos(v_acomp.responsavel, 'pedido', 'Produto para produzir: ' || coalesce(v_produto,'?'),
              'Pedido ' || v_pedido || ' item ' || v_item || ' passou para "Produzir" (antes: ' || coalesce(v_old.status_origem,'—') || ').',
              'produzir:' || v_chave || ':' || v_hash_rel);
          elsif v_acomp.chave is not null then
            perform public.painel_notificar_pedidos(v_acomp.responsavel, 'pedido', 'Pedido acompanhado mudou: ' || v_pedido,
              'Item ' || v_item || ' (' || coalesce(v_produto,'?') || '): ' ||
              (select string_agg(x.key || ' ' || coalesce(v_rel_old->>x.key,'—') || ' → ' || coalesce(x.value #>> '{}','—'), '; ')
                 from jsonb_each(v_rel) x where (v_rel_old->x.key) is distinct from x.value),
              'alterado:' || v_chave || ':' || v_hash_rel);
          end if;
        end if;
      end if;
    end loop;

    if v_cab is null then raise exception 'A planilha veio vazia.'; end if;
    if v_linhas = 0 then
      raise exception 'A planilha veio sem nenhum pedido. Nada foi marcado como saído (pode ser erro na planilha).';
    end if;

    -- quem não veio desta vez saiu da planilha (liberado, faturado ou
    -- cancelado no Protheus): fica guardado, só deixa de estar "presente"
    for s in
      update public.painel_pedido_item set presente = false, sumiu_em = now()
       where presente and not (chave = any(v_vistos))
      returning chave, pedido, item, produto, status_origem, qt_liberada
    loop
      v_sum := v_sum + 1;
      insert into public.painel_pedido_evento (chave, tipo, antes)
      values (s.chave, 'sumiu', jsonb_build_object('status', s.status_origem, 'qt', s.qt_liberada));
      select * into v_acomp from public.painel_pedido_acomp where chave = s.chave;
      if v_acomp.chave is not null then
        perform public.painel_notificar_pedidos(v_acomp.responsavel, 'pedido', 'Pedido acompanhado saiu da planilha: ' || s.pedido,
          'Item ' || s.item || ' (' || coalesce(s.produto,'?') || ') não está mais no RELATÓRIO 0101 — confira se foi liberado.',
          'sumiu:' || s.chave || ':' || to_char(public.painel_agora(), 'YYYY-MM-DD'));
      end if;
    end loop;

    update public.painel_pedido_sync set fim = clock_timestamp(), ok = true, linhas = v_linhas, novos = v_novos,
           alterados = v_alt, sumidos = v_sum, voltaram = v_volt, avisos = v_avisos[1:50],
           atualizacao_planilha = v_atual
     where id = v_sync;
    return jsonb_build_object('ok', true, 'linhas', v_linhas, 'novos', v_novos, 'alterados', v_alt,
                              'sumidos', v_sum, 'voltaram', v_volt, 'avisos', to_jsonb(v_avisos[1:50]),
                              'atualizacao_planilha', v_atual);
  exception when others then
    get stacked diagnostics v_err = message_text;
    update public.painel_pedido_sync set fim = clock_timestamp(), ok = false, erro = left(v_err, 500) where id = v_sync;
    -- uma vez por hora, não a cada tentativa
    perform public.painel_notificar_lideres('sync_erro', 'Pedidos: a sincronização com a planilha falhou',
      left(v_err, 500), 'pedidos', 'sync_erro:' || to_char(public.painel_agora(), 'YYYY-MM-DD"T"HH24'));
    return jsonb_build_object('ok', false, 'erro', v_err);
  end;
end $$;
revoke execute on function public.painel_pedidos_sincronizar(text,int) from public, anon, authenticated;

-- Botão "Verificar atualização" (só líder). O tempo do login no Supabase é
-- curto (8 s por requisição), por isso o download aqui tem teto de 6 s.
create or replace function public.painel_pedidos_verificar() returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder verifica a atualização.'; end if;
  if exists (select 1 from public.painel_pedido_sync where origem = 'manual' and inicio > now() - interval '1 minute') then
    raise exception 'Acabou de verificar. Espere um minuto.';
  end if;
  return public.painel_pedidos_sincronizar('manual', 6000);
end $$;

-- ------------------------------------------- acompanhamento (líder/responsável)
create or replace function public.painel_pedido_acomp_salvar(p_chave text, p_campos jsonb) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_nome text := public.painel_meu_nome(); v_item public.painel_pedido_item; v_antes public.painel_pedido_acomp;
  v_depois public.painel_pedido_acomp; v_dem text; v_d jsonb; v_lim date;
begin
  if v_nome is null then raise exception 'Sem acesso ao painel.'; end if;
  if not public.painel_eh_lider()
     and not exists (select 1 from public.painel_responsaveis_pedidos() x where x = auth.uid()) then
    raise exception 'Só a líder e quem cuida do relatório de pedidos trancados acompanham pedidos.';
  end if;
  select * into v_item from public.painel_pedido_item where chave = p_chave;
  if not found then raise exception 'Item não encontrado.'; end if;
  select * into v_antes from public.painel_pedido_acomp where chave = p_chave;

  v_dem := v_antes.demanda_id;
  if p_campos ? 'demanda_id' then
    v_dem := nullif(trim(coalesce(p_campos->>'demanda_id','')),'');
    if v_dem is not null then
      select e into v_d from public.painel_producao p
        cross join lateral jsonb_array_elements(coalesce(p.dados->'demandasLog','[]'::jsonb)) e
       where p.id = 'principal' and e->>'id' = v_dem limit 1;
      if v_d is null then raise exception 'Demanda não encontrada.'; end if;
      -- vínculo seguro: a demanda não pode ser anterior ao pedido
      v_lim := least(v_item.primeiro_visto::date, coalesce(v_item.dt_lib_fin, 'infinity'::date),
                     coalesce(v_item.data_lib_financeiro, 'infinity'::date)) - 3;
      if coalesce(v_d->>'data','') !~ '^\d{4}-\d{2}-\d{2}$' or (v_d->>'data')::date < v_lim then
        raise exception 'Essa demanda é de antes do pedido existir (%). Escolha uma do período do pedido.', to_char(v_lim + 3, 'DD/MM/YYYY');
      end if;
    end if;
  end if;

  insert into public.painel_pedido_acomp as t (chave, demanda_id, justificativa_bloqueio, responsavel, observacao,
    atualizado_por, atualizado_em)
  values (p_chave, v_dem,
    case when p_campos ? 'justificativa_bloqueio' then nullif(left(trim(coalesce(p_campos->>'justificativa_bloqueio','')),500),'') else v_antes.justificativa_bloqueio end,
    case when p_campos ? 'responsavel' then nullif(left(trim(coalesce(p_campos->>'responsavel','')),80),'') else v_antes.responsavel end,
    case when p_campos ? 'observacao' then nullif(left(trim(coalesce(p_campos->>'observacao','')),500),'') else v_antes.observacao end,
    v_nome, now())
  on conflict (chave) do update set demanda_id = excluded.demanda_id,
    justificativa_bloqueio = excluded.justificativa_bloqueio, responsavel = excluded.responsavel,
    observacao = excluded.observacao, atualizado_por = excluded.atualizado_por, atualizado_em = excluded.atualizado_em
  returning * into v_depois;

  insert into public.painel_pedido_evento (chave, tipo, antes, depois, quem)
  values (p_chave, 'acomp', case when v_antes.chave is null then null else to_jsonb(v_antes) end, to_jsonb(v_depois), v_nome);

  -- vinculou a uma demanda que já está concluída: avisa na hora
  if v_dem is not null and v_dem is distinct from v_antes.demanda_id and v_d->>'status' = 'Concluída' then
    perform public.painel_notificar_pedidos(v_depois.responsavel, 'pedido',
      'Produção concluída — verificar liberação: ' || v_item.pedido,
      'Item ' || v_item.item || ' (' || coalesce(v_item.produto,'?') || '): a demanda "' || (v_d->>'demanda') ||
      '" de ' || coalesce(v_d->>'colaborador','?') || ' está concluída. O status na planilha é "' ||
      coalesce(v_item.status_origem,'—') || '".',
      'produzido:' || p_chave || ':' || v_dem);
  end if;
end $$;

revoke execute on function public.painel_pedidos_verificar(), public.painel_pedido_acomp_salvar(text,jsonb)
  from public, anon;
grant execute on function public.painel_pedidos_verificar(), public.painel_pedido_acomp_salvar(text,jsonb)
  to authenticated;

-- --------------------- demanda vinculada concluída → "verificar liberação"
create or replace function public.painel_producao_pedidos_concluidos() returns trigger
language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  if new.dados->'demandasLog' is not distinct from old.dados->'demandasLog' then return null; end if;
  if not exists (select 1 from public.painel_pedido_acomp where demanda_id is not null) then return null; end if;
  for r in
    with n as (
      select e->>'id' as id, e->>'demanda' as demanda, e->>'colaborador' as colab
        from jsonb_array_elements(coalesce(new.dados->'demandasLog','[]'::jsonb)) e
       where e->>'status' = 'Concluída'
    ), o as (
      select e->>'id' as id
        from jsonb_array_elements(coalesce(old.dados->'demandasLog','[]'::jsonb)) e
       where e->>'status' = 'Concluída'
    )
    select a.chave, a.responsavel, n.id, n.demanda, n.colab, i.pedido, i.item, i.produto, i.status_origem
      from n
      join public.painel_pedido_acomp a on a.demanda_id = n.id
      join public.painel_pedido_item i on i.chave = a.chave
     where not exists (select 1 from o where o.id = n.id)
  loop
    perform public.painel_notificar_pedidos(r.responsavel, 'pedido',
      'Produção concluída — verificar liberação: ' || r.pedido,
      'Item ' || r.item || ' (' || coalesce(r.produto,'?') || '): "' || r.demanda || '" concluída por ' ||
      coalesce(r.colab,'?') || '. Status na planilha: "' || coalesce(r.status_origem,'—') || '".',
      'produzido:' || r.chave || ':' || r.id);
  end loop;
  return null;
end $$;
revoke execute on function public.painel_producao_pedidos_concluidos() from public, anon, authenticated;
drop trigger if exists trg_painel_producao_pedidos on public.painel_producao;
create trigger trg_painel_producao_pedidos after update on public.painel_producao
  for each row execute function public.painel_producao_pedidos_concluidos();

-- ------------------------------------------------------------- agendamento
create extension if not exists pg_cron;
do $$ begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'painel-pedidos-sync';
  perform cron.schedule('painel-pedidos-sync', '20 * * * *', $c$select public.painel_pedidos_sincronizar('cron')$c$);
end $$;
