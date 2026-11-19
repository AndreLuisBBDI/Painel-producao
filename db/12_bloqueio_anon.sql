-- ============================================================
-- Painel de Produção — fecha a porta para quem não entrou
-- ============================================================
--
-- Rodar SÓ DEPOIS que o painel com login estiver no ar (index.html novo):
-- a partir daqui o navegador sem sessão não lê nem grava nada.
--
--   painel_producao      ler: quem tem acesso ativo; gravar direto: só a
--                        líder (o auxiliar grava pelas funções do 10_);
--   painel_producao_hist só a líder lê;
--   painel_producao_log  grava quem tem acesso; só a líder lê;
--   presença             quem tem acesso; cada um mexe só na própria linha.
--
-- Depende do 10_usuarios_permissoes.sql. Idempotente.

-- ------------------------------------------------------------ estado
drop policy if exists painel_producao_ler      on public.painel_producao;
drop policy if exists painel_producao_criar    on public.painel_producao;
drop policy if exists painel_producao_alterar  on public.painel_producao;

create policy painel_producao_ler on public.painel_producao
  for select to authenticated using (public.painel_ativo());
create policy painel_producao_criar on public.painel_producao
  for insert to authenticated with check (id = 'principal' and public.painel_eh_lider());
create policy painel_producao_alterar on public.painel_producao
  for update to authenticated using (id = 'principal' and public.painel_eh_lider())
  with check (id = 'principal' and public.painel_eh_lider());

revoke all on public.painel_producao from public, anon, authenticated;
grant select, insert, update on public.painel_producao to authenticated;

drop policy if exists painel_producao_hist_ler on public.painel_producao_hist;
create policy painel_producao_hist_ler on public.painel_producao_hist
  for select to authenticated using (public.painel_eh_lider());
revoke all on public.painel_producao_hist from public, anon, authenticated;
grant select on public.painel_producao_hist to authenticated;
revoke all on sequence public.painel_producao_hist_seq_seq from public, anon, authenticated;

-- --------------------------------------------------------------- log
drop policy if exists painel_producao_log_ler    on public.painel_producao_log;
drop policy if exists painel_producao_log_gravar on public.painel_producao_log;
create policy painel_producao_log_ler on public.painel_producao_log
  for select to authenticated using (public.painel_eh_lider());
-- escrever pode; reescrever e apagar, não. O "quem" é carimbado pelo gatilho.
create policy painel_producao_log_gravar on public.painel_producao_log
  for insert to authenticated with check (public.painel_ativo());
revoke all on public.painel_producao_log from public, anon, authenticated;
grant select, insert on public.painel_producao_log to authenticated;
revoke all on sequence public.painel_producao_log_seq_seq from public, anon, authenticated;
grant usage, select on sequence public.painel_producao_log_seq_seq to authenticated;

-- ---------------------------------------------------------- presença
drop policy if exists painel_producao_presenca_ler    on public.painel_producao_presenca;
drop policy if exists painel_producao_presenca_entrar on public.painel_producao_presenca;
drop policy if exists painel_producao_presenca_bater  on public.painel_producao_presenca;
drop policy if exists painel_producao_presenca_limpar on public.painel_producao_presenca;
create policy painel_producao_presenca_ler on public.painel_producao_presenca
  for select to authenticated using (public.painel_ativo());
create policy painel_producao_presenca_entrar on public.painel_producao_presenca
  for insert to authenticated with check (public.painel_ativo());
create policy painel_producao_presenca_bater on public.painel_producao_presenca
  for update to authenticated using (quem = public.painel_meu_nome()) with check (public.painel_ativo());
-- apagar só fantasma: quem está online de verdade não pode ser derrubado
create policy painel_producao_presenca_limpar on public.painel_producao_presenca
  for delete to authenticated using (public.painel_ativo() and visto_em < now() - interval '2 hours');
revoke all on public.painel_producao_presenca from public, anon, authenticated;
grant select, insert, update, delete on public.painel_producao_presenca to authenticated;

-- ------------------------------------------- demandas em andamento antigas
-- Até aqui "Hora fim" de uma demanda em andamento era a previsão. Agora a
-- previsão tem campo próprio e "fim" é só o término real: move o valor.
update public.painel_producao p
   set dados = jsonb_set(p.dados, '{demandasLog}', (
         select coalesce(jsonb_agg(
                  case when e->>'status' = 'Em andamento' and not (e ? 'previsto')
                       then e || jsonb_build_object('previsto', coalesce(e->>'fim',''), 'fim', '')
                       else e end
                  order by o), '[]'::jsonb)
           from jsonb_array_elements(p.dados->'demandasLog') with ordinality x(e, o))),
       rev = p.rev + 1, atualizado_em = now(), atualizado_por = 'migração 12'
 where p.id = 'principal'
   and exists (select 1 from jsonb_array_elements(coalesce(p.dados->'demandasLog','[]'::jsonb)) e
                where e->>'status' = 'Em andamento' and not (e ? 'previsto'));

-- e as que já passaram do encerramento do dia viram Atrasada agora
select public.painel_marcar_atrasadas();
