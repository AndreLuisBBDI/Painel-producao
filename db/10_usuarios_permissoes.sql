-- ============================================================
-- Painel de Produção — usuários, papéis, demandas travadas e avisos
-- ============================================================
--
-- Até aqui o painel não tinha login: a chave publicável era de todo mundo
-- e quem abria a página podia gravar o estado inteiro. Este arquivo põe
-- cada pessoa numa conta própria e divide o painel em dois papéis:
--
--   líder     cria e desativa contas, edita o que já foi concluído,
--             regulariza atrasos e decide os pedidos de ajuste;
--   auxiliar  inicia e conclui as PRÓPRIAS demandas e consulta o resto.
--
-- O auxiliar não grava o jsonb do estado: tudo o que ele faz passa por uma
-- função daqui (security definer), que confere quem é, o horário e o
-- status antes de mexer numa demanda só. A líder continua gravando o
-- estado como sempre (fusão de três lados), porque é ela quem importa o
-- TOTVS, edita metas e lança produção.
--
-- O fechamento das políticas antigas (anon lendo e gravando tudo) fica no
-- 12_bloqueio_anon.sql, que só roda DEPOIS de o painel novo estar no ar —
-- senão a página antiga, ainda aberta nos PCs, perde a nuvem no meio do dia.
--
-- Idempotente: pode rodar de novo.
-- Ordem: 10 → 11 → (contas iniciais) → publicar o painel → 12 → 13.
-- O 13 troca as regras de senha daqui (só o admin). Rodou o 10 de novo?
-- Rode o 13 em seguida, senão a líder volta a trocar senha dos outros.

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------- contas
create table if not exists public.painel_usuario (
  user_id      uuid primary key references auth.users(id) on delete cascade,
  email        text not null unique,
  nome         text not null,
  papel        text not null default 'auxiliar',
  ativo        boolean not null default true,
  trocar_senha boolean not null default true,
  criado_em    timestamptz not null default now(),
  criado_por   text,
  constraint painel_usuario_email_minusculo check (email = lower(email)),
  constraint painel_usuario_nome_cabe check (char_length(nome) between 1 and 80),
  constraint painel_usuario_papel_valido check (papel in ('lider','auxiliar'))
);
alter table public.painel_usuario enable row level security;
-- tabela nova nasce com ALL para authenticated: tira tudo e devolve só a leitura
revoke all on public.painel_usuario from public, anon, authenticated;
grant select on public.painel_usuario to authenticated;

-- ------------------------------------------------- quem é quem (helpers)
create or replace function public.painel_eh_lider() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select u.papel = 'lider' from public.painel_usuario u
                    where u.user_id = auth.uid() and u.ativo), false)
$$;

create or replace function public.painel_ativo() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists(select 1 from public.painel_usuario u where u.user_id = auth.uid() and u.ativo)
$$;

create or replace function public.painel_meu_nome() returns text
language sql stable security definer set search_path = '' as $$
  select u.nome from public.painel_usuario u where u.user_id = auth.uid() and u.ativo
$$;

-- "Felipe" lançado antes do cadastro e "Felipe Gomes da Silva" são a mesma
-- pessoa: o painel já compara assim (mesmaPessoa) e o banco acompanha.
create or replace function public.painel_mesma_pessoa(a text, b text) returns boolean
language sql immutable set search_path = '' as $$
  select coalesce(trim(a),'') <> '' and coalesce(trim(b),'') <> '' and (
         lower(trim(a)) = lower(trim(b))
      or lower(trim(b)) like lower(trim(a)) || ' %'
      or lower(trim(a)) like lower(trim(b)) || ' %')
$$;

revoke execute on function public.painel_eh_lider(), public.painel_ativo(), public.painel_meu_nome()
  from public, anon;
grant execute on function public.painel_eh_lider(), public.painel_ativo(), public.painel_meu_nome()
  to authenticated;

drop policy if exists painel_usuario_ler on public.painel_usuario;
create policy painel_usuario_ler on public.painel_usuario for select to authenticated
  using (user_id = auth.uid() or public.painel_eh_lider());

-- ------------------------------------------------------- horário de Brasília
-- O encerramento vem da Configuração (metasProducao.horaEncerramento). A
-- demanda em andamento vira atrasada 15 min depois dele: quem termina às
-- 18h17 ainda tem tempo de clicar em Concluir.
create or replace function public.painel_agora() returns timestamp
language sql stable set search_path = '' as $$
  select (now() at time zone 'America/Sao_Paulo')
$$;

create or replace function public.painel_encerramento(p_dados jsonb) returns text
language sql immutable set search_path = '' as $$
  select case when coalesce(p_dados #>> '{metasProducao,horaEncerramento}','') ~ '^([01]\d|2[0-3]):[0-5]\d$'
              then p_dados #>> '{metasProducao,horaEncerramento}' else '18:18' end
$$;

create or replace function public.painel_limite_dia(p_dados jsonb, p_dia date) returns timestamp
language sql immutable set search_path = '' as $$
  select p_dia + public.painel_encerramento(p_dados)::time + interval '15 minutes'
$$;

create or replace function public.painel_hora_valida(p text) returns boolean
language sql immutable set search_path = '' as $$
  select coalesce(p,'') ~ '^([01]\d|2[0-3]):[0-5]\d$'
$$;

-- ------------------------------------------------------------ notificações
create table if not exists public.painel_notificacao (
  id           bigserial primary key,
  destinatario uuid not null references auth.users(id) on delete cascade,
  tipo         text not null,
  titulo       text not null,
  texto        text,
  link         text,
  chave        text not null default gen_random_uuid()::text,
  criado_em    timestamptz not null default now(),
  lida_em      timestamptz,
  -- constraint inteira (não índice parcial): é ela que impede o aviso repetido
  constraint painel_notificacao_sem_repetir unique (destinatario, chave),
  constraint painel_notificacao_tipo_cabe check (char_length(tipo) between 1 and 40),
  constraint painel_notificacao_titulo_cabe check (char_length(titulo) between 1 and 160),
  constraint painel_notificacao_texto_cabe check (texto is null or char_length(texto) <= 2000),
  constraint painel_notificacao_link_cabe check (link is null or char_length(link) <= 200),
  constraint painel_notificacao_chave_cabe check (char_length(chave) between 1 and 200)
);
create index if not exists painel_notificacao_caixa
  on public.painel_notificacao (destinatario, criado_em desc);
alter table public.painel_notificacao enable row level security;
revoke all on public.painel_notificacao from public, anon, authenticated;
grant select on public.painel_notificacao to authenticated;
grant update (lida_em) on public.painel_notificacao to authenticated;
grant insert (destinatario, tipo, titulo, texto, link, chave) on public.painel_notificacao to authenticated;
grant usage, select on sequence public.painel_notificacao_id_seq to authenticated;

drop policy if exists painel_notificacao_ler on public.painel_notificacao;
create policy painel_notificacao_ler on public.painel_notificacao for select to authenticated
  using (destinatario = auth.uid());
drop policy if exists painel_notificacao_marcar on public.painel_notificacao;
create policy painel_notificacao_marcar on public.painel_notificacao for update to authenticated
  using (destinatario = auth.uid()) with check (destinatario = auth.uid());
-- o próprio navegador só cria aviso para si mesmo (o de "faltam 6 minutos"
-- e o resumo de desempenho da líder); os avisos para outras pessoas nascem
-- nas funções daqui
drop policy if exists painel_notificacao_criar on public.painel_notificacao;
create policy painel_notificacao_criar on public.painel_notificacao for insert to authenticated
  with check (destinatario = auth.uid() and public.painel_ativo());

create or replace function public.painel_notificar(p_dest uuid, p_tipo text, p_titulo text,
  p_texto text, p_link text, p_chave text) returns void
language sql volatile security definer set search_path = '' as $$
  insert into public.painel_notificacao (destinatario, tipo, titulo, texto, link, chave)
  select p_dest, left(p_tipo,40), left(p_titulo,160), left(p_texto,2000), left(p_link,200),
         left(coalesce(p_chave, gen_random_uuid()::text),200)
  where p_dest is not null
  on conflict (destinatario, chave) do nothing
$$;

create or replace function public.painel_notificar_lideres(p_tipo text, p_titulo text,
  p_texto text, p_link text, p_chave text) returns void
language sql volatile security definer set search_path = '' as $$
  -- insert direto (e não select de função): select numa função sql pode
  -- parar na primeira linha, e só a primeira líder seria avisada
  insert into public.painel_notificacao (destinatario, tipo, titulo, texto, link, chave)
  select u.user_id, left(p_tipo,40), left(p_titulo,160), left(p_texto,2000), left(p_link,200),
         left(coalesce(p_chave, gen_random_uuid()::text),200)
    from public.painel_usuario u where u.papel = 'lider' and u.ativo
  on conflict (destinatario, chave) do nothing
$$;

create or replace function public.painel_notificar_nome(p_nome text, p_tipo text, p_titulo text,
  p_texto text, p_link text, p_chave text) returns void
language sql volatile security definer set search_path = '' as $$
  insert into public.painel_notificacao (destinatario, tipo, titulo, texto, link, chave)
  select u.user_id, left(p_tipo,40), left(p_titulo,160), left(p_texto,2000), left(p_link,200),
         left(coalesce(p_chave, gen_random_uuid()::text),200)
    from public.painel_usuario u where u.ativo and public.painel_mesma_pessoa(p_nome, u.nome)
  on conflict (destinatario, chave) do nothing
$$;

revoke execute on function public.painel_notificar(uuid,text,text,text,text,text),
  public.painel_notificar_lideres(text,text,text,text,text),
  public.painel_notificar_nome(text,text,text,text,text,text)
  from public, anon, authenticated;

-- ------------------------------------------------------------ log interno
create or replace function public.painel_log(p_quem text, p_acao text, p_detalhe text, p_dados jsonb)
returns void language sql volatile security definer set search_path = '' as $$
  insert into public.painel_producao_log (quem, acao, detalhe, dados)
  values (left(coalesce(nullif(p_quem,''),'sistema'),80), left(p_acao,40), left(p_detalhe,500), p_dados)
$$;
revoke execute on function public.painel_log(text,text,text,jsonb) from public, anon, authenticated;

-- ------------------------------------------------------------ criar conta
-- Interna: só o próprio banco (e o script das contas iniciais) chama.
-- A autenticação é a mesma do abastecimento: se o e-mail já tem conta lá,
-- o painel só ganha a ligação e a senha continua a que a pessoa já usa.
create or replace function public.painel_usuario_criar_interno(p_email text, p_nome text,
  p_papel text, p_senha text, p_criado_por text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_email text := lower(trim(coalesce(p_email,'')));
  v_nome  text := trim(coalesce(p_nome,''));
  v_uid   uuid;
  v_criado boolean := false;
begin
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-mail inválido.'; end if;
  if v_nome = '' or char_length(v_nome) > 80 then raise exception 'Informe o nome (até 80 letras).'; end if;
  if coalesce(p_papel,'') not in ('lider','auxiliar') then raise exception 'Papel inválido.'; end if;
  if exists(select 1 from public.painel_usuario where email = v_email) then
    raise exception 'Esse e-mail já tem acesso ao painel.';
  end if;

  select id into v_uid from auth.users where lower(email) = v_email limit 1;
  if v_uid is null then
    if coalesce(char_length(p_senha),0) < 8 then
      raise exception 'A senha provisória precisa de pelo menos 8 caracteres.';
    end if;
    v_uid := gen_random_uuid();
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at, confirmation_token, recovery_token,
      email_change_token_new, email_change, email_change_token_current, phone_change, phone_change_token,
      reauthentication_token)
    values ('00000000-0000-0000-0000-000000000000', v_uid, 'authenticated', 'authenticated', v_email,
      extensions.crypt(p_senha, extensions.gen_salt('bf', 10)), now(),
      '{"provider":"email","providers":["email"]}'::jsonb,
      jsonb_build_object('nome', v_nome, 'origem', 'painel-producao'),
      now(), now(), '', '', '', '', '', '', '', '');
    insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (v_uid::text, v_uid, jsonb_build_object('sub', v_uid::text, 'email', v_email,
      'email_verified', true, 'phone_verified', false), 'email', null, now(), now());
    v_criado := true;
  end if;

  insert into public.painel_usuario (user_id, email, nome, papel, ativo, trocar_senha, criado_por)
  values (v_uid, v_email, v_nome, p_papel, true, v_criado, p_criado_por);
  return jsonb_build_object('user_id', v_uid, 'criado', v_criado);
end $$;
revoke execute on function public.painel_usuario_criar_interno(text,text,text,text,text)
  from public, anon, authenticated;

create or replace function public.painel_usuario_criar(p_email text, p_nome text, p_papel text, p_senha text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare v jsonb; v_eu text := public.painel_meu_nome();
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder cria usuários.'; end if;
  v := public.painel_usuario_criar_interno(p_email, p_nome, p_papel, p_senha, v_eu);
  perform public.painel_log(v_eu, 'usuario', 'Criou o acesso de ' || trim(p_nome) || ' (' || p_papel || ')',
    jsonb_build_object('user_id', v->>'user_id', 'papel', p_papel, 'conta_nova', v->'criado'));
  return v;
end $$;

-- A lista sai inteira só para a líder; para os outros, vazia.
drop function if exists public.painel_usuarios_listar();   -- o 13 muda o retorno
create function public.painel_usuarios_listar()
returns table (user_id uuid, email text, nome text, papel text, ativo boolean, trocar_senha boolean,
               criado_em timestamptz, ultimo_acesso timestamptz, conta_do_painel boolean)
language sql stable security definer set search_path = '' as $$
  select u.user_id, u.email, u.nome, u.papel, u.ativo, u.trocar_senha, u.criado_em,
         a.last_sign_in_at, coalesce(a.raw_user_meta_data->>'origem','') = 'painel-producao'
    from public.painel_usuario u join auth.users a on a.id = u.user_id
   where public.painel_eh_lider()
   order by u.ativo desc, u.papel, u.nome
$$;

create or replace function public.painel_usuario_alterar(p_user_id uuid, p_nome text, p_papel text, p_ativo boolean)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_antes public.painel_usuario; v_depois public.painel_usuario; v_eu text := public.painel_meu_nome();
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder altera usuários.'; end if;
  select * into v_antes from public.painel_usuario where user_id = p_user_id for update;
  if not found then raise exception 'Usuário não encontrado.'; end if;
  if p_papel is not null and p_papel not in ('lider','auxiliar') then raise exception 'Papel inválido.'; end if;
  if p_nome is not null and (trim(p_nome) = '' or char_length(trim(p_nome)) > 80) then
    raise exception 'Informe o nome (até 80 letras).';
  end if;
  update public.painel_usuario
     set nome  = coalesce(nullif(trim(p_nome),''), nome),
         papel = coalesce(p_papel, papel),
         ativo = coalesce(p_ativo, ativo)
   where user_id = p_user_id
  returning * into v_depois;
  if not exists(select 1 from public.painel_usuario where papel = 'lider' and ativo) then
    raise exception 'O painel precisa de pelo menos uma líder ativa.';
  end if;
  -- não derruba a sessão no Supabase (a conta é a mesma do abastecimento):
  -- desativado, o RLS já fecha tudo na requisição seguinte
  perform public.painel_log(v_eu, 'usuario', 'Alterou o acesso de ' || v_depois.nome,
    jsonb_build_object('user_id', p_user_id,
      'antes', jsonb_build_object('nome', v_antes.nome, 'papel', v_antes.papel, 'ativo', v_antes.ativo),
      'depois', jsonb_build_object('nome', v_depois.nome, 'papel', v_depois.papel, 'ativo', v_depois.ativo)));
end $$;

-- Senha provisória: só para conta criada PELO painel. Conta que já existia
-- (abastecimento) não pode ter a senha trocada por aqui, senão a líder do
-- painel tomaria a conta de outro sistema.
create or replace function public.painel_usuario_senha(p_user_id uuid, p_senha text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_nome text; v_origem text; v_eu text := public.painel_meu_nome();
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder redefine senhas.'; end if;
  if p_user_id = auth.uid() then raise exception 'Para a sua própria senha, use "Trocar minha senha".'; end if;
  select u.nome, coalesce(a.raw_user_meta_data->>'origem','') into v_nome, v_origem
    from public.painel_usuario u join auth.users a on a.id = u.user_id where u.user_id = p_user_id;
  if v_nome is null then raise exception 'Usuário não encontrado.'; end if;
  if v_origem <> 'painel-producao' then
    raise exception 'Essa conta é compartilhada com outro sistema; a pessoa usa "Esqueci a senha" na tela de entrada.';
  end if;
  if coalesce(char_length(p_senha),0) < 8 then raise exception 'A senha provisória precisa de pelo menos 8 caracteres.'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_senha, extensions.gen_salt('bf', 10)),
         updated_at = now() where id = p_user_id;
  update public.painel_usuario set trocar_senha = true where user_id = p_user_id;
  perform public.painel_log(v_eu, 'usuario', 'Definiu senha provisória para ' || v_nome,
    jsonb_build_object('user_id', p_user_id));
end $$;

-- Excluir é tirar o acesso ao painel. A conta de login continua (pode ser a
-- do abastecimento) e o histórico de demandas fica, porque é por nome.
create or replace function public.painel_usuario_excluir(p_user_id uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_antes public.painel_usuario; v_eu text := public.painel_meu_nome();
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder exclui usuários.'; end if;
  if p_user_id = auth.uid() then raise exception 'Você não pode excluir o próprio acesso.'; end if;
  delete from public.painel_usuario where user_id = p_user_id returning * into v_antes;
  if v_antes.user_id is null then raise exception 'Usuário não encontrado.'; end if;
  if not exists(select 1 from public.painel_usuario where papel = 'lider' and ativo) then
    raise exception 'O painel precisa de pelo menos uma líder ativa.';
  end if;
  perform public.painel_log(v_eu, 'usuario', 'Excluiu o acesso de ' || v_antes.nome,
    jsonb_build_object('user_id', p_user_id, 'email_dominio', split_part(v_antes.email,'@',2),
                       'papel', v_antes.papel));
end $$;

-- Troca da própria senha: a obrigatória do primeiro acesso e a do
-- "Esqueci a senha" (o link do e-mail abre uma sessão de recuperação).
create or replace function public.painel_trocar_senha(p_nova text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_nome text;
begin
  select nome into v_nome from public.painel_usuario where user_id = auth.uid() and ativo;
  if v_nome is null then raise exception 'Sem acesso ao painel.'; end if;
  if coalesce(char_length(p_nova),0) < 8 then raise exception 'A senha precisa de pelo menos 8 caracteres.'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_nova, extensions.gen_salt('bf', 10)),
         updated_at = now() where id = auth.uid();
  update public.painel_usuario set trocar_senha = false where user_id = auth.uid();
  perform public.painel_log(v_nome, 'usuario', 'Trocou a própria senha', null);
end $$;

-- ------------------------------------------------- demanda: aplicar uma mudança
-- Mexe num item de demandasLog dentro do jsonb, com a linha travada. A
-- revisão sobe: o painel aberto nos outros PCs traz a mudança e a fusão
-- de três lados a aceita como "só o outro mexeu".
create or replace function public.painel_demanda_aplicar(p_id text, p_patch jsonb, p_quem text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare v_dados jsonb; v_idx int; v_antes jsonb; v_depois jsonb;
begin
  select dados into v_dados from public.painel_producao where id = 'principal' for update;
  if v_dados is null then raise exception 'Estado do painel não encontrado.'; end if;
  select (e.ord - 1)::int, e.val into v_idx, v_antes
    from jsonb_array_elements(coalesce(v_dados->'demandasLog','[]'::jsonb)) with ordinality as e(val, ord)
   where e.val->>'id' = p_id limit 1;
  if v_idx is null then raise exception 'Demanda não encontrada (pode ter sido apagada). Atualize a tela.'; end if;
  v_depois := v_antes || p_patch;
  update public.painel_producao
     set dados = jsonb_set(v_dados, array['demandasLog', v_idx::text], v_depois),
         rev = rev + 1, atualizado_em = now(), atualizado_por = left(coalesce(p_quem,'sistema'),80)
   where id = 'principal';
  return jsonb_build_object('antes', v_antes, 'depois', v_depois);
end $$;
revoke execute on function public.painel_demanda_aplicar(text,jsonb,text) from public, anon, authenticated;

-- só os campos que um ajuste pode mexer, e só se vierem no formato certo
create or replace function public.painel_ajuste_limpar(p jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from (
    select k, to_jsonb(trim(p->>k)) v from unnest(array['data','inicio','fim','demanda','status']) k
     where p ? k and case k
       when 'data'    then coalesce(p->>k,'') ~ '^\d{4}-\d{2}-\d{2}$'
       when 'inicio'  then public.painel_hora_valida(p->>k)
       when 'fim'     then public.painel_hora_valida(p->>k)
       when 'demanda' then char_length(trim(coalesce(p->>k,''))) between 1 and 120
       when 'status'  then p->>k = 'Concluída'
     end) s
$$;

-- -------------------------------------------- demanda: registrar (auxiliar)
create or replace function public.painel_demanda_registrar(p_demanda text, p_inicio text, p_fim text,
  p_previsto text, p_status text, p_motivo text) returns text
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_nome text := public.painel_meu_nome();
  v_dados jsonb; v_agora timestamp := public.painel_agora(); v_hoje date := v_agora::date;
  v_tol time := (v_agora + interval '5 minutes')::time;
  v_id text := gen_random_uuid()::text; v_item jsonb;
begin
  if v_nome is null then raise exception 'Sem acesso ao painel.'; end if;
  if char_length(trim(coalesce(p_demanda,''))) not between 1 and 120 then raise exception 'Escolha a demanda.'; end if;
  if not public.painel_hora_valida(p_inicio) then raise exception 'Hora de início inválida.'; end if;
  if p_inicio::time > v_tol then raise exception 'A hora de início não pode ser depois de agora.'; end if;
  select dados into v_dados from public.painel_producao where id = 'principal' for update;
  if v_dados is null then raise exception 'Estado do painel não encontrado.'; end if;
  if v_agora > public.painel_limite_dia(v_dados, v_hoje) then
    raise exception 'O expediente de hoje já fechou (encerramento %). Peça à líder para registrar.',
      public.painel_encerramento(v_dados);
  end if;
  if p_status = 'Concluída' then
    if not public.painel_hora_valida(p_fim) then raise exception 'Informe a hora de término.'; end if;
    if p_fim::time <= p_inicio::time then raise exception 'O término precisa ser depois do início.'; end if;
    if p_fim::time > v_tol then raise exception 'A hora de término não pode ser depois de agora.'; end if;
  elsif p_status = 'Em andamento' then
    if not public.painel_hora_valida(p_previsto) then raise exception 'Informe a previsão de término.'; end if;
    if p_previsto::time <= p_inicio::time then raise exception 'A previsão precisa ser depois do início.'; end if;
  else
    raise exception 'Status inválido: a demanda nasce em andamento ou concluída.';
  end if;

  v_item := jsonb_build_object(
    'id', v_id, 'colaborador', v_nome, 'demanda', trim(p_demanda), 'data', v_hoje::text,
    'inicio', p_inicio, 'fim', case when p_status = 'Concluída' then p_fim else '' end,
    'previsto', case when p_status = 'Em andamento' then p_previsto else coalesce(nullif(p_previsto,''), '') end,
    'status', p_status, 'motivo', left(trim(coalesce(p_motivo,'')),300),
    'criadoPor', v_nome, 'criadoEm', now());
  if p_status = 'Concluída' then v_item := v_item || jsonb_build_object('concluidoEm', now()); end if;
  update public.painel_producao
     set dados = jsonb_set(v_dados, '{demandasLog}', coalesce(v_dados->'demandasLog','[]'::jsonb) || jsonb_build_array(v_item)),
         rev = rev + 1, atualizado_em = now(), atualizado_por = v_nome
   where id = 'principal';
  perform public.painel_log(v_nome, 'demanda', 'Registrou ' || trim(p_demanda) || ' (' || p_status || ')',
    jsonb_build_object('id', v_id, 'depois', v_item));
  return v_id;
end $$;

-- --------------------------------------------- demanda: concluir (auxiliar)
create or replace function public.painel_demanda_concluir(p_id text, p_fim text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare
  v_nome text := public.painel_meu_nome(); v_dados jsonb; v_d jsonb;
  v_agora timestamp := public.painel_agora(); v_r jsonb;
begin
  if v_nome is null then raise exception 'Sem acesso ao painel.'; end if;
  if not public.painel_hora_valida(p_fim) then raise exception 'Preencha a hora de término.'; end if;
  select dados into v_dados from public.painel_producao where id = 'principal';
  select e into v_d from jsonb_array_elements(coalesce(v_dados->'demandasLog','[]'::jsonb)) e
   where e->>'id' = p_id limit 1;
  if v_d is null then raise exception 'Demanda não encontrada. Atualize a tela.'; end if;
  if not public.painel_mesma_pessoa(v_d->>'colaborador', v_nome) and not public.painel_eh_lider() then
    raise exception 'Você só pode concluir as suas demandas.';
  end if;
  if v_d->>'status' <> 'Em andamento' then
    raise exception 'Essa demanda não está mais em andamento (status: %).', v_d->>'status';
  end if;
  if not public.painel_eh_lider() and
     ((v_d->>'data') <> v_agora::date::text or v_agora > public.painel_limite_dia(v_dados, v_agora::date)) then
    raise exception 'O dia dessa demanda já fechou. Peça a regularização à líder.';
  end if;
  if p_fim::time <= (v_d->>'inicio')::time then raise exception 'O término precisa ser depois do início.'; end if;
  if (v_d->>'data') = v_agora::date::text and p_fim::time > (v_agora + interval '5 minutes')::time then
    raise exception 'A hora de término não pode ser depois de agora.';
  end if;
  v_r := public.painel_demanda_aplicar(p_id,
    jsonb_build_object('fim', p_fim, 'status', 'Concluída', 'concluidoEm', now(), 'concluidoPor', v_nome,
                       'previsto', coalesce(nullif(v_d->>'previsto',''), '')), v_nome);
  perform public.painel_log(v_nome, 'demanda', 'Concluiu ' || (v_d->>'demanda'),
    jsonb_build_object('id', p_id, 'antes', v_r->'antes', 'depois', v_r->'depois'));
end $$;

-- ------------------------------------------ demanda: regularizar (só líder)
-- Atrasada que a líder confirma ter sido concluída no dia: ganha o horário
-- certo e passa a contar nos indicadores. Sem horário, a justificativa fica
-- registrada e ela continua atrasada. O carimbo atrasadaEm nunca sai.
create or replace function public.painel_demanda_regularizar(p_id text, p_fim text, p_justificativa text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare
  v_nome text := public.painel_meu_nome(); v_dados jsonb; v_d jsonb; v_patch jsonb; v_r jsonb;
  v_reg jsonb;
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder regulariza demandas.'; end if;
  if char_length(trim(coalesce(p_justificativa,''))) < 5 then raise exception 'Escreva a justificativa.'; end if;
  select dados into v_dados from public.painel_producao where id = 'principal';
  select e into v_d from jsonb_array_elements(coalesce(v_dados->'demandasLog','[]'::jsonb)) e
   where e->>'id' = p_id limit 1;
  if v_d is null then raise exception 'Demanda não encontrada. Atualize a tela.'; end if;
  if v_d->>'status' not in ('Atrasada','Em andamento') then
    raise exception 'Só demanda atrasada (ou em andamento) se regulariza; para concluída, use Editar.';
  end if;
  if nullif(p_fim,'') is not null then
    if not public.painel_hora_valida(p_fim) then raise exception 'Hora de término inválida.'; end if;
    if p_fim::time <= (v_d->>'inicio')::time then raise exception 'O término precisa ser depois do início.'; end if;
  end if;
  v_reg := jsonb_build_object('tipo','regularizacao', 'em', now(), 'por', v_nome,
    'justificativa', left(trim(p_justificativa),500),
    'antes', jsonb_build_object('status', v_d->>'status', 'fim', coalesce(v_d->>'fim','')),
    'depois', jsonb_build_object('status', case when nullif(p_fim,'') is null then v_d->>'status' else 'Concluída' end,
                                 'fim', coalesce(nullif(p_fim,''), v_d->>'fim', '')));
  v_patch := jsonb_build_object('ajustes', coalesce(v_d->'ajustes','[]'::jsonb) || jsonb_build_array(v_reg),
                                'regularizado', v_reg);
  if nullif(p_fim,'') is not null then
    v_patch := v_patch || jsonb_build_object('fim', p_fim, 'status', 'Concluída', 'concluidoPor', v_nome);
  end if;
  v_r := public.painel_demanda_aplicar(p_id, v_patch, v_nome);
  perform public.painel_log(v_nome, 'regularizacao',
    'Regularizou ' || (v_d->>'demanda') || ' de ' || (v_d->>'colaborador') || ' (' || (v_d->>'data') || ')',
    jsonb_build_object('id', p_id, 'justificativa', p_justificativa, 'antes', v_r->'antes', 'depois', v_r->'depois'));
  perform public.painel_notificar_nome(v_d->>'colaborador', 'regularizacao', 'Demanda regularizada pela líder',
    (v_d->>'demanda') || ' de ' || to_char((v_d->>'data')::date,'DD/MM') || ': ' || left(trim(p_justificativa),300),
    'demandas', 'regularizada:' || p_id || ':' || extract(epoch from now())::bigint);
end $$;

-- ------------------------------------------- atrasadas: virada automática
create or replace function public.painel_marcar_atrasadas() returns int
language plpgsql volatile security definer set search_path = '' as $$
declare v_dados jsonb; v_lista jsonb; v_mudadas jsonb; v_qtd int; v_agora timestamp := public.painel_agora(); r jsonb;
begin
  select dados into v_dados from public.painel_producao where id = 'principal' for update;
  if v_dados is null then return 0; end if;
  with e as (
    select val, ord,
           val->>'status' = 'Em andamento'
           and coalesce(val->>'data','') ~ '^\d{4}-\d{2}-\d{2}$'
           and v_agora >= public.painel_limite_dia(v_dados, (val->>'data')::date) as vira
      from jsonb_array_elements(coalesce(v_dados->'demandasLog','[]'::jsonb)) with ordinality x(val, ord)
  ), m as (
    select ord, vira,
           case when vira then val || jsonb_build_object('status','Atrasada', 'atrasadaEm', now(),
                 'previsto', coalesce(nullif(val->>'previsto',''), nullif(val->>'fim',''), ''), 'fim', '')
                else val end as val
      from e
  )
  select jsonb_agg(val order by ord), count(*) filter (where vira), jsonb_agg(val) filter (where vira)
    into v_lista, v_qtd, v_mudadas from m;
  if coalesce(v_qtd,0) = 0 then return 0; end if;
  update public.painel_producao
     set dados = jsonb_set(v_dados, '{demandasLog}', v_lista),
         rev = rev + 1, atualizado_em = now(), atualizado_por = 'sistema (atrasadas)'
   where id = 'principal';
  for r in select x from jsonb_array_elements(v_mudadas) x loop
    perform public.painel_notificar_nome(r->>'colaborador', 'atrasada', 'Demanda atrasada',
      (r->>'demanda') || ' de ' || to_char((r->>'data')::date,'DD/MM') ||
      ' não foi finalizada até o encerramento. A regularização é com a líder.',
      'demandas', 'atrasada:' || (r->>'id'));
    perform public.painel_notificar_lideres('atrasada', 'Demanda atrasada: ' || left(r->>'colaborador',60),
      (r->>'demanda') || ' de ' || to_char((r->>'data')::date,'DD/MM') ||
      ' ficou em andamento depois do encerramento.',
      'demandas', 'atrasada:' || (r->>'id'));
  end loop;
  perform public.painel_log('sistema', 'demanda', v_qtd || ' demanda(s) virou(aram) atrasada(s)',
    jsonb_build_object('ids', (select jsonb_agg(x->'id') from jsonb_array_elements(v_mudadas) x)));
  return v_qtd;
end $$;
revoke execute on function public.painel_marcar_atrasadas() from public, anon, authenticated;

-- --------------------------------------------------- pedidos de ajuste
create table if not exists public.painel_ajuste (
  id               bigserial primary key,
  demanda_id       text not null,
  solicitante      uuid not null references auth.users(id) on delete cascade,
  solicitante_nome text not null,
  justificativa    text not null,
  alteracao        jsonb not null default '{}'::jsonb,
  anterior         jsonb,
  status           text not null default 'pendente',
  decidido_por     text,
  decidido_em      timestamptz,
  resposta         text,
  criado_em        timestamptz not null default now(),
  constraint painel_ajuste_status_valido check (status in ('pendente','aprovado','recusado')),
  constraint painel_ajuste_justificativa_cabe check (char_length(justificativa) between 5 and 500),
  constraint painel_ajuste_resposta_cabe check (resposta is null or char_length(resposta) <= 500)
);
-- um pedido aberto por demanda (índice parcial: nada faz ON CONFLICT nele)
create unique index if not exists painel_ajuste_um_pendente
  on public.painel_ajuste (demanda_id) where status = 'pendente';
alter table public.painel_ajuste enable row level security;
revoke all on public.painel_ajuste from public, anon, authenticated;
grant select on public.painel_ajuste to authenticated;
drop policy if exists painel_ajuste_ler on public.painel_ajuste;
create policy painel_ajuste_ler on public.painel_ajuste for select to authenticated
  using (solicitante = auth.uid() or public.painel_eh_lider());

create or replace function public.painel_ajuste_solicitar(p_demanda_id text, p_justificativa text, p_alteracao jsonb)
returns bigint language plpgsql volatile security definer set search_path = '' as $$
declare v_nome text := public.painel_meu_nome(); v_dados jsonb; v_d jsonb; v_alt jsonb; v_id bigint;
begin
  if v_nome is null then raise exception 'Sem acesso ao painel.'; end if;
  if char_length(trim(coalesce(p_justificativa,''))) < 5 then raise exception 'Escreva a justificativa.'; end if;
  select dados into v_dados from public.painel_producao where id = 'principal';
  select e into v_d from jsonb_array_elements(coalesce(v_dados->'demandasLog','[]'::jsonb)) e
   where e->>'id' = p_demanda_id limit 1;
  if v_d is null then raise exception 'Demanda não encontrada. Atualize a tela.'; end if;
  if not public.painel_mesma_pessoa(v_d->>'colaborador', v_nome) then
    raise exception 'Você só pode pedir ajuste nas suas demandas.';
  end if;
  if v_d->>'status' not in ('Concluída','Atrasada') then
    raise exception 'Ajuste é para demanda concluída ou atrasada; em andamento, use Concluir.';
  end if;
  if exists(select 1 from public.painel_ajuste where demanda_id = p_demanda_id and status = 'pendente') then
    raise exception 'Já existe um pedido de ajuste aberto para essa demanda.';
  end if;
  v_alt := public.painel_ajuste_limpar(coalesce(p_alteracao,'{}'::jsonb));
  if v_alt = '{}'::jsonb then raise exception 'Diga o que precisa mudar (horário, data ou demanda).'; end if;
  insert into public.painel_ajuste (demanda_id, solicitante, solicitante_nome, justificativa, alteracao, anterior)
  values (p_demanda_id, auth.uid(), v_nome, left(trim(p_justificativa),500), v_alt,
          jsonb_build_object('data', v_d->>'data', 'inicio', v_d->>'inicio', 'fim', v_d->>'fim',
                             'demanda', v_d->>'demanda', 'status', v_d->>'status'))
  returning id into v_id;
  perform public.painel_notificar_lideres('ajuste', 'Pedido de ajuste: ' || left(v_nome,60),
    (v_d->>'demanda') || ' de ' || to_char((v_d->>'data')::date,'DD/MM') || ' — ' || left(trim(p_justificativa),300),
    'demandas', 'ajuste:' || v_id);
  perform public.painel_log(v_nome, 'ajuste', 'Pediu ajuste em ' || (v_d->>'demanda'),
    jsonb_build_object('ajuste', v_id, 'id', p_demanda_id, 'alteracao', v_alt, 'justificativa', p_justificativa));
  return v_id;
end $$;

create or replace function public.painel_ajuste_decidir(p_id bigint, p_aprovar boolean, p_resposta text,
  p_alteracao jsonb default null) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_nome text := public.painel_meu_nome(); v_aj public.painel_ajuste; v_dados jsonb; v_d jsonb;
  v_alt jsonb; v_novo jsonb; v_reg jsonb; v_patch jsonb; v_r jsonb;
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder decide pedidos de ajuste.'; end if;
  select * into v_aj from public.painel_ajuste where id = p_id for update;
  if not found then raise exception 'Pedido não encontrado.'; end if;
  if v_aj.status <> 'pendente' then raise exception 'Esse pedido já foi decidido.'; end if;

  if not p_aprovar then
    if char_length(trim(coalesce(p_resposta,''))) < 3 then raise exception 'Diga o motivo da recusa.'; end if;
    update public.painel_ajuste set status = 'recusado', decidido_por = v_nome, decidido_em = now(),
           resposta = left(trim(p_resposta),500) where id = p_id;
  else
    select dados into v_dados from public.painel_producao where id = 'principal';
    select e into v_d from jsonb_array_elements(coalesce(v_dados->'demandasLog','[]'::jsonb)) e
     where e->>'id' = v_aj.demanda_id limit 1;
    if v_d is null then raise exception 'A demanda desse pedido não existe mais.'; end if;
    v_alt := public.painel_ajuste_limpar(coalesce(p_alteracao, v_aj.alteracao));
    if v_alt = '{}'::jsonb then raise exception 'Nada a aplicar: informe o que muda.'; end if;
    v_novo := v_d || v_alt;
    -- atrasada que ganha horário de término passa a concluída
    if v_d->>'status' = 'Atrasada' and public.painel_hora_valida(v_novo->>'fim') then
      v_novo := v_novo || jsonb_build_object('status','Concluída');
    end if;
    if v_novo->>'status' = 'Concluída' then
      if not public.painel_hora_valida(v_novo->>'fim') then raise exception 'Concluída precisa de hora de término.'; end if;
      if (v_novo->>'fim')::time <= (v_novo->>'inicio')::time then raise exception 'O término precisa ser depois do início.'; end if;
    end if;
    v_reg := jsonb_build_object('tipo','ajuste', 'ajusteId', p_id, 'em', now(), 'por', v_nome,
      'solicitante', v_aj.solicitante_nome, 'justificativa', v_aj.justificativa,
      'resposta', nullif(left(trim(coalesce(p_resposta,'')),500),''),
      'antes', jsonb_build_object('data', v_d->>'data', 'inicio', v_d->>'inicio', 'fim', v_d->>'fim',
                                  'demanda', v_d->>'demanda', 'status', v_d->>'status'),
      'depois', jsonb_build_object('data', v_novo->>'data', 'inicio', v_novo->>'inicio', 'fim', v_novo->>'fim',
                                   'demanda', v_novo->>'demanda', 'status', v_novo->>'status'));
    v_patch := jsonb_build_object('data', v_novo->>'data', 'inicio', v_novo->>'inicio', 'fim', v_novo->>'fim',
                                  'demanda', v_novo->>'demanda', 'status', v_novo->>'status',
                                  'ajustes', coalesce(v_d->'ajustes','[]'::jsonb) || jsonb_build_array(v_reg));
    if v_d->>'status' = 'Atrasada' and v_novo->>'status' = 'Concluída' then
      v_patch := v_patch || jsonb_build_object('regularizado', v_reg, 'concluidoPor', v_nome);
    end if;
    v_r := public.painel_demanda_aplicar(v_aj.demanda_id, v_patch, v_nome);
    update public.painel_ajuste set status = 'aprovado', decidido_por = v_nome, decidido_em = now(),
           resposta = nullif(left(trim(coalesce(p_resposta,'')),500),''), alteracao = v_alt where id = p_id;
  end if;

  perform public.painel_log(v_nome, 'ajuste',
    case when p_aprovar then 'Aprovou' else 'Recusou' end || ' o ajuste de ' || v_aj.solicitante_nome,
    jsonb_build_object('ajuste', p_id, 'id', v_aj.demanda_id, 'resposta', p_resposta,
                       'antes', v_r->'antes', 'depois', v_r->'depois'));
  perform public.painel_notificar(v_aj.solicitante, 'ajuste',
    case when p_aprovar then 'Ajuste aprovado' else 'Ajuste recusado' end,
    coalesce(nullif(trim(coalesce(p_resposta,'')),''), case when p_aprovar then 'A líder aplicou a correção.' else '' end),
    'demandas', 'ajuste_decidido:' || p_id);
end $$;

-- --------------------------------------------------- quem fez: o banco carimba
-- Com login, o "quem" do log, da presença e da última gravação é o nome da
-- conta — não o que o navegador disser.
create or replace function public.painel_carimbar_quem() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v text;
begin
  if auth.uid() is not null then
    v := public.painel_meu_nome();
    if v is not null then new.quem := v; end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_painel_producao_log_quem on public.painel_producao_log;
create trigger trg_painel_producao_log_quem before insert on public.painel_producao_log
  for each row execute function public.painel_carimbar_quem();
drop trigger if exists trg_painel_producao_presenca_quem on public.painel_producao_presenca;
create trigger trg_painel_producao_presenca_quem before insert or update on public.painel_producao_presenca
  for each row execute function public.painel_carimbar_quem();

-- Na linha do estado: carimba quem gravou e não deixa sumir demanda que já
-- foi atrasada (histórico de atraso nunca se apaga — se uma gravação vier
-- sem ela, ela volta para a lista).
create or replace function public.painel_producao_guardar() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v text; v_faltam jsonb;
begin
  if auth.uid() is not null then
    v := public.painel_meu_nome();
    if v is not null then new.atualizado_por := v; end if;
  end if;
  select jsonb_agg(o.val order by o.ord) into v_faltam
    from jsonb_array_elements(coalesce(old.dados->'demandasLog','[]'::jsonb)) with ordinality o(val, ord)
   where coalesce(o.val->>'atrasadaEm','') <> ''
     and not exists (select 1 from jsonb_array_elements(coalesce(new.dados->'demandasLog','[]'::jsonb)) n(val)
                      where n.val->>'id' = o.val->>'id');
  if v_faltam is not null then
    new.dados := jsonb_set(new.dados, '{demandasLog}', coalesce(new.dados->'demandasLog','[]'::jsonb) || v_faltam);
  end if;
  return new;
end $$;
-- o nome começa com "g": dispara antes do trg_painel_producao_versionar
drop trigger if exists trg_painel_producao_guardar on public.painel_producao;
create trigger trg_painel_producao_guardar before update on public.painel_producao
  for each row execute function public.painel_producao_guardar();

-- funções que o navegador chama: só com login (o RLS/papel é conferido dentro)
revoke execute on function
  public.painel_usuario_criar(text,text,text,text), public.painel_usuarios_listar(),
  public.painel_usuario_alterar(uuid,text,text,boolean), public.painel_usuario_senha(uuid,text),
  public.painel_usuario_excluir(uuid), public.painel_trocar_senha(text),
  public.painel_demanda_registrar(text,text,text,text,text,text), public.painel_demanda_concluir(text,text),
  public.painel_demanda_regularizar(text,text,text),
  public.painel_ajuste_solicitar(text,text,jsonb), public.painel_ajuste_decidir(bigint,boolean,text,jsonb)
  from public, anon;
grant execute on function
  public.painel_usuario_criar(text,text,text,text), public.painel_usuarios_listar(),
  public.painel_usuario_alterar(uuid,text,text,boolean), public.painel_usuario_senha(uuid,text),
  public.painel_usuario_excluir(uuid), public.painel_trocar_senha(text),
  public.painel_demanda_registrar(text,text,text,text,text,text), public.painel_demanda_concluir(text,text),
  public.painel_demanda_regularizar(text,text,text),
  public.painel_ajuste_solicitar(text,text,jsonb), public.painel_ajuste_decidir(bigint,boolean,text,jsonb)
  to authenticated;
revoke execute on function public.painel_carimbar_quem(), public.painel_producao_guardar()
  from public, anon, authenticated;

-- ------------------------------------------------------------- agendamento
create extension if not exists pg_cron;
do $$ begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'painel-marcar-atrasadas';
  perform cron.schedule('painel-marcar-atrasadas', '*/10 * * * *', 'select public.painel_marcar_atrasadas()');
end $$;
