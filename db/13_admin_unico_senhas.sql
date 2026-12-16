-- ============================================================
-- Painel de Produção — um admin só, e só ele troca senha dos outros
-- ============================================================
--
-- Até aqui qualquer líder gerava senha nova para um colega. Como o login é
-- o mesmo do painel de abastecimento, isso abria a conta da pessoa lá
-- também. Agora existe UM admin do painel (marca na própria conta):
--
--   admin     é líder e é o único que gera senha nova para outra pessoa;
--   líder     continua criando acesso, mudando perfil e desativando, mas
--             não troca senha e não mexe no acesso do admin;
--   todos     continuam trocando a PRÓPRIA senha (mínimo de 12 caracteres,
--             igual à regra do login do abastecimento).
--
-- A marca de admin só se põe pelo banco: nenhuma função daqui a concede.
-- Como o repositório é público, o e-mail do admin não fica neste arquivo.
--
-- Idempotente. Rodar DEPOIS do 10 (e de novo, se o 10 for rodado outra vez)
-- e ANTES de publicar o painel que lê a coluna "admin".

begin;

alter table public.painel_usuario add column if not exists admin boolean not null default false;
create unique index if not exists painel_usuario_um_admin on public.painel_usuario ((true)) where admin;

create or replace function public.painel_eh_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select u.admin and u.papel = 'lider' from public.painel_usuario u
                    where u.user_id = auth.uid() and u.ativo), false)
$$;
revoke execute on function public.painel_eh_admin() from public, anon;
grant execute on function public.painel_eh_admin() to authenticated;

-- ------------------------------------------------ senha de outra pessoa
create or replace function public.painel_usuario_senha(p_user_id uuid, p_senha text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_nome text; v_origem text; v_eu text := public.painel_meu_nome();
begin
  if not public.painel_eh_admin() then raise exception 'Só o admin do painel troca a senha de outra pessoa.'; end if;
  if p_user_id = auth.uid() then raise exception 'Para a sua própria senha, use o botão "Senha" no alto da tela.'; end if;
  select u.nome, coalesce(a.raw_user_meta_data->>'origem','') into v_nome, v_origem
    from public.painel_usuario u join auth.users a on a.id = u.user_id where u.user_id = p_user_id;
  if v_nome is null then raise exception 'Usuário não encontrado.'; end if;
  if v_origem <> 'painel-producao' then
    raise exception 'Essa conta nasceu no painel de abastecimento. A pessoa usa "Esqueci minha senha" na tela de entrada.';
  end if;
  if coalesce(char_length(p_senha),0) < 12 then raise exception 'A senha provisória precisa de pelo menos 12 caracteres.'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_senha, extensions.gen_salt('bf', 10)),
         updated_at = now() where id = p_user_id;
  update public.painel_usuario set trocar_senha = true where user_id = p_user_id;
  perform public.painel_log(v_eu, 'usuario', 'Definiu senha provisória para ' || v_nome,
    jsonb_build_object('user_id', p_user_id));
end $$;

-- ------------------------------------------------------- a própria senha
create or replace function public.painel_trocar_senha(p_nova text)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_nome text;
begin
  select nome into v_nome from public.painel_usuario where user_id = auth.uid() and ativo;
  if v_nome is null then raise exception 'Sem acesso ao painel.'; end if;
  if coalesce(char_length(p_nova),0) < 12 then raise exception 'A senha precisa de pelo menos 12 caracteres.'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_nova, extensions.gen_salt('bf', 10)),
         updated_at = now() where id = auth.uid();
  update public.painel_usuario set trocar_senha = false where user_id = auth.uid();
  perform public.painel_log(v_nome, 'usuario', 'Trocou a própria senha', null);
end $$;

-- ------------------------- conta nova: senha provisória de 12 ou mais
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
    if coalesce(char_length(p_senha),0) < 12 then
      raise exception 'A senha provisória precisa de pelo menos 12 caracteres.';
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

-- ------------------------------------ o acesso do admin ninguém derruba
-- Sem isto uma líder desativaria o admin e não sobraria quem troca senha.
create or replace function public.painel_usuario_alterar(p_user_id uuid, p_nome text, p_papel text, p_ativo boolean)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_antes public.painel_usuario; v_depois public.painel_usuario; v_eu text := public.painel_meu_nome();
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder altera usuários.'; end if;
  select * into v_antes from public.painel_usuario where user_id = p_user_id for update;
  if not found then raise exception 'Usuário não encontrado.'; end if;
  if p_papel is not null and p_papel not in ('lider','auxiliar') then raise exception 'Papel inválido.'; end if;
  if v_antes.admin and (p_user_id is distinct from auth.uid() or p_papel = 'auxiliar' or p_ativo is false) then
    raise exception 'O acesso do admin do painel não pode ser alterado por aqui.';
  end if;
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
  perform public.painel_log(v_eu, 'usuario', 'Alterou o acesso de ' || v_depois.nome,
    jsonb_build_object('user_id', p_user_id,
      'antes', jsonb_build_object('nome', v_antes.nome, 'papel', v_antes.papel, 'ativo', v_antes.ativo),
      'depois', jsonb_build_object('nome', v_depois.nome, 'papel', v_depois.papel, 'ativo', v_depois.ativo)));
end $$;

create or replace function public.painel_usuario_excluir(p_user_id uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_antes public.painel_usuario; v_eu text := public.painel_meu_nome();
begin
  if not public.painel_eh_lider() then raise exception 'Só a líder exclui usuários.'; end if;
  if p_user_id = auth.uid() then raise exception 'Você não pode excluir o próprio acesso.'; end if;
  delete from public.painel_usuario where user_id = p_user_id returning * into v_antes;
  if v_antes.user_id is null then raise exception 'Usuário não encontrado.'; end if;
  if v_antes.admin then raise exception 'O acesso do admin do painel não pode ser excluído.'; end if;
  if not exists(select 1 from public.painel_usuario where papel = 'lider' and ativo) then
    raise exception 'O painel precisa de pelo menos uma líder ativa.';
  end if;
  perform public.painel_log(v_eu, 'usuario', 'Excluiu o acesso de ' || v_antes.nome,
    jsonb_build_object('user_id', p_user_id, 'email_dominio', split_part(v_antes.email,'@',2),
                       'papel', v_antes.papel));
end $$;

-- A lista ganha a coluna "admin" (mudar o retorno exige recriar a função).
drop function if exists public.painel_usuarios_listar();
create function public.painel_usuarios_listar()
returns table (user_id uuid, email text, nome text, papel text, ativo boolean, trocar_senha boolean,
               criado_em timestamptz, ultimo_acesso timestamptz, conta_do_painel boolean, admin boolean)
language sql stable security definer set search_path = '' as $$
  select u.user_id, u.email, u.nome, u.papel, u.ativo, u.trocar_senha, u.criado_em,
         a.last_sign_in_at, coalesce(a.raw_user_meta_data->>'origem','') = 'painel-producao', u.admin
    from public.painel_usuario u join auth.users a on a.id = u.user_id
   where public.painel_eh_lider()
   order by u.ativo desc, u.papel, u.nome
$$;
revoke execute on function public.painel_usuarios_listar() from public, anon;
grant execute on function public.painel_usuarios_listar() to authenticated;

commit;

-- Marcar o admin (rodar no SQL Editor, com o e-mail dele; só cabe um):
--   update public.painel_usuario set admin = true where email = '<e-mail do admin>' and papel = 'lider';
