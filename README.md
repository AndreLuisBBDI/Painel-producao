# Painel de Produção

Painel do Grupo BBDI para acompanhar produção por grupo, colaborador e dia:
lançamentos, capacidade instalada, metas, pedidos diários, justificativas e
clima da equipe. Um arquivo HTML só, sem build.

- **No ar:** https://painel-producao-two.vercel.app/
- **Publicar:** `git push` na `main` — a Vercel sobe o `index.html` da raiz.

## Os dados ficam na nuvem

Até 17/09/2026 o painel guardava tudo em `localStorage`. Isso não era um
bug de sincronização: **não existia sincronização nenhuma**. Quem importava
o TOTVS num computador via os números só naquele computador, e cada máquina
tinha a sua verdade particular.

Agora a verdade é uma linha no Supabase e o `localStorage` é só uma cópia
para a tela abrir na hora e para o painel continuar funcionando sem internet.

| onde | o quê |
|---|---|
| projeto Supabase | `nuxbnsdkddudwkzijexw` (o mesmo do abastecimento — a org está no limite de 2 projetos do plano gratuito) |
| tabela | `public.painel_producao`, uma linha só: `id = 'principal'` |
| conteúdo | o estado inteiro em `jsonb`, mais `rev`, `atualizado_em`, `atualizado_por` |
| histórico | `public.painel_producao_hist` guarda as 20 últimas versões, gravadas por gatilho |
| DDL | [`db/painel_producao.sql`](db/painel_producao.sql) |

O painel não tem login. A chave publicável é a de todo mundo, então o que
dá para travar está travado: uma linha só, `insert` e `update` presos a
`id = 'principal'`, **sem política de delete**, e o histórico é só de
leitura para o navegador — quem escreve nele é o gatilho.

### Como duas máquinas não se atropelam

Duas coisas, e as duas importam:

**1. `rev`, contra gravação em cima de cópia velha.** Quem grava diz qual
revisão leu (`.eq("rev", n)`). Se alguém salvou no meio, o `update` não
casa linha nenhuma — o supabase-js **não trata isso como erro**, devolve
`data: null` — o painel puxa o que chegou, funde e tenta de novo (até 4
vezes).

**2. Fusão de três lados (base / este PC / nuvem).** Não é "o último que
gravou ganha": isso apagaria a importação do outro. Cada coleção tem chave
própria (`lancamentos` por `id`, `grupos` por `nome`, `gruposFinos` por
`codigo`) e cada item é decidido separadamente:

- item que só existe num lado → fica;
- item que sumiu de um lado mas **estava na base** → foi apagado de
  propósito, continua apagado;
- **a menos que** o outro lado o tenha alterado — aí a alteração ganha.
  Apagar num PC não engole em silêncio a correção feita no outro;
- mesmo item mexido nos dois → vale o deste PC, e o painel conta o conflito;
- primeiro contacto (sem base) → união, ninguém perde nada.

Para valores soltos (capacidade, metas) não há como fundir: quem mexeu
sozinho ganha; se os dois mexeram, vale o deste PC.

A prova disso é código que roda:

```
node tools/teste-sincronizacao.js     # 30 asserções
```

### Ids estáveis

Duas máquinas que produzem o mesmo registro têm de produzir a **mesma
chave**, senão a fusão duplica tudo. Todo lançamento **gerado por
máquina** tira o id do próprio conteúdo:

- o histórico semeado usa `hist-<data>-<grupo>-<colaborador>-<qtd>`;
- a importação TOTVS usa `totvs-<data>-<grupo>-<grupoFino>-<colaborador>`
  (é exatamente a chave por onde `agregarRegistros` já agrupa, então não
  colide).

Lançamento digitado à mão fica com id aleatório de propósito: duas pessoas
podem produzir a mesma peça no mesmo dia e são dois lançamentos de verdade.

E a semeadura do histórico só acontece **depois** que a nuvem respondeu:
um navegador novo que semeasse antes empurraria 376 lançamentos por cima
do que já existe.

**O conserto dos PCs antigos.** Até 17/09/2026 o histórico era semeado com
`crypto.randomUUID()` — cada computador tinha 376 ids só dele. Ao encontrar
a nuvem pela primeira vez nada casava e os 376 viravam **752**. Por isso
`normalizarIdsImportados()` roda em tudo que entra, venha do `localStorage`
ou da nuvem: reescreve os ids importados para a chave do conteúdo e junta
os que caem na mesma chave. Um estado já duplicado se desfaz sozinho na
primeira leitura, sem ninguém apagar nada à mão.

### O selo no cabeçalho

| selo | o que quer dizer |
|---|---|
| 🟢 (bolinha verde) | quem está com o painel aberto agora — clicar abre a aba **Logs** |
| ☁️ Sincronizado | a nuvem tem o que está na tela |
| ⏳ Enviando… | gravando |
| ⚠️ Nuvem fora — salvo neste PC | sem tabela, sem rede ou erro; o painel continua funcionando e sobe quando voltar |
| 💾 Só neste PC | o supabase-js não carregou |

### "Usar os dados deste PC"

Botão em **Dados e backup**. Manda o estado desta máquina por cima da
nuvem, **sem fundir**. Serve para duas situações:

- **o arranque** — o computador que já tinha os dados de verdade dita o
  ponto de partida;
- **emergência** — a fusão deixou a nuvem errada e alguém precisa mandar
  nela.

Não é caminho sem volta: a versão anterior fica em `painel_producao_hist`.

## Quem fez o quê: a aba Logs

A aba **Logs** responde duas perguntas: *quem está aqui agora* e *quem fez
o quê, quando*. As duas coisas moram em tabelas próprias, **fora** do
`jsonb` do estado — e isso é decisão, não preguiça. O estado é um bloco
que se funde e se reescreve inteiro a cada gravação; log é o contrário
disso: linha que nasce, não muda e não some. Juntos, cada lançamento
reenviaria o histórico de acessos inteiro, e a fusão de três lados teria
de resolver conflito em algo que, por definição, não conflita.

| tabela | o quê |
|---|---|
| `public.painel_producao_log` | `quem`, `acao`, `detalhe`, `dados` (jsonb), `criado_em` |
| `public.painel_producao_presenca` | `quem` (chave primária), `visto_em`, `aba` |
| DDL | [`db/painel_producao_log.sql`](db/painel_producao_log.sql) |

**O log é só de escrita.** Não é promessa no código: `anon` tem `select` e
`insert` e mais nada, então `update` e `delete` voltam `42501` mesmo que
alguém use a chave publicável na mão. Os campos têm teto (`quem` 80,
`acao` 40, `detalhe` 500) para que a tabela não vire depósito.

O que fica registrado: acesso, importação do TOTVS (arquivo, período,
quantos lançamentos, quantos substituídos), importação de vendas médias,
lançamento manual, exclusão, backup exportado, backup restaurado, "usar
os dados deste PC", capacidade, metas, cadastro de pessoas (renomear,
desativar, excluir, juntar) e demanda editada.

Um acesso vale por **visita, não por F5**: quem recarrega cinco vezes
testando alguma coisa não vira cinco linhas (janela de 30 min por nome).
Trocar o nome no alto da tela conta como visita nova — é outra pessoa
sentada ali.

**A presença é por tabela, não por Realtime Presence** — a chave nova não
é JWT. Cada painel aberto bate na sua linha a cada 30 s (`quem` é chave
primária, então duas abas da mesma pessoa são uma linha só e a tabela não
acumula fantasma). Está online quem bateu nos últimos 100 s. Fechar a aba
tira a pessoa da lista na hora, por um `PATCH` com `keepalive` que joga a
última batida para o passado — **não** um delete: a política só deixa
apagar linha parada há mais de 2 h, para ninguém derrubar quem está
mesmo trabalhando.

O nome que aparece nas duas telas vem de tabela pública e escrita com a
chave que está dentro do `index.html`. Nada que saia dali entra no HTML
sem passar por `esc()`.

## Pessoas: um cadastro, vários nomes

A mesma pessoa chega ao painel com nomes diferentes. O TOTVS grava o login
(`felipe.gomes` vira "Felipe"), o cadastro guarda o nome completo e cada
demanda guarda o nome que estava no cadastro no dia do registro ("Pedro
Henrique" e, depois, "Pedro Henrique Rodrigues da Silva"). **Nenhum
registro é reescrito para acertar isso.** Trocar o `colaborador` de um
lançamento importado mudaria o id dele (ver *Ids estáveis*), e a fusão com
a nuvem passaria a ter dois. Quem diz quem é quem é o cadastro
(`pessoaDoNome`), nesta ordem:

1. o nome do cadastro;
2. os **outros nomes** (`apelidos`) da pessoa;
3. o primeiro nome, só quando **um único** cadastro tem aquele primeiro
   nome. Com dois "Pedro", o painel não chuta: a tela pede o login de cada
   um em "Outros nomes".

Os campos `apelidos` e `ativo` são opcionais e **não** ganham valor padrão
em `migrarEstado`: ausente quer dizer "sem apelidos" e "ativo". A base da
fusão é o documento cru, então um padrão gravado ali faria cada PC achar
que a equipe mudou.

- **Renomear** guarda como "outro nome" todo nome que já levava à pessoa:
  o antigo, o login do TOTVS e o nome de uma demanda velha.
- **Desativar** tira a pessoa das listas de escolha ("Você é", Demandas e
  Observações) e não esconde nada do histórico.
- **Excluir** só sai para quem não tem registro nenhum. Com histórico, o
  painel oferece desativar.
- **Juntar**, em "Nomes repetidos ou sem cadastro", resolve nome duplicado
  acrescentando um "outro nome". Não mexe em registro.

Tudo isso vai para a aba Logs (ação `pessoa`). Editar ou apagar uma
demanda também vai: editar grava `demanda` com antes e depois, apagar
grava `exclusao`.

## Ritmo da meta e capacidade

Os **dias úteis** vão de segunda a sexta, sem feriados nacionais, Carnaval
e Corpus Christi (`feriadosDoAno`, com a Páscoa calculada). A lista saiu
dos dados: de janeiro a outubro de 2026 nenhum desses dias teve uma peça
lançada. Já 08/09 e a segunda da Penha, que são feriados de Vitória,
tiveram produção normal, por isso feriado municipal não entra. Sábado
trabalhado soma no produzido e não vira dia útil. O dia de hoje só conta
como fechado depois que tiver produção lançada, senão o "deveria ter
produzido" cobraria o dia inteiro às 8 h.

A **capacidade real** é a soma do que cada pessoa com meta entregou por dia
trabalhado no mês. Quem ainda não produziu no mês entra pela meta diária.
O **teto** vem de Configurações → Capacidade da equipe, convertido em
peças pelo tempo padrão da mistura de produtos do mês. O veredito compara
a necessidade por dia útil com a capacidade real: até 90% é suficiente,
até 100% está perto do limite e acima disso a meta passa da capacidade.

## Modelos diferentes

Modelo é código de produto (coluna **D3 Cod** do export de bipagem), não
peça. A importação passou a guardar, em cada lançamento, `produtos`:
`{código: peças}`. A chave e o id do lançamento continuam os mesmos.
Lançamento importado antes disso não tem o campo. A tela mostra "—" ou
"≥ N" e pede para **reimportar o arquivo do TOTVS** daquelas datas: a
reimportação substitui os mesmos ids, com as mesmas quantidades, e só
acrescenta os códigos (conferido com o arquivo de 01/07 a 26/09/2026:
1.514 lançamentos, nenhuma quantidade diferente). Custa uns 25 KB por mês
no `jsonb`.

## Horas: equivalentes x registradas

O painel soma duas horas que não são a mesma coisa. Por isso cada tabela
mostra as duas separadas e o total ao lado:

- **horas equivalentes de produção**: uma estimativa, peças × tempo padrão
  de cada produto (`minutosEstimadoLancamento`);
- **horas registradas em demandas**: o início e o fim anotados na aba
  Demandas.

O status dos dias (mínimo de horas) continua calculado como antes. As
demandas do dia aparecem ao lado só como contexto.

## Textos explicativos: resumo e "Ver mais"

Todo `<p class="note">` com mais de uma linha e meia ganha o atributo `data-resumo` com uma frase curta.
Ao abrir a página, `prepararNotas()` põe o resumo na frente e guarda o texto inteiro atrás de **Ver mais**
(**Ver menos** recolhe). O texto original continua no HTML como estava: os nós são movidos, não copiados,
então ids dentro do texto (`#pessoasComMetaRef`, `#metaHorasRef`) seguem sendo atualizados pelo render.
Nota criada por script precisa chamar `prepararNotas(caixa)` depois do `innerHTML`, como faz `renderNomesSoltos()`.

Tipografia: Manrope nos títulos e botões, Inter no texto, IBM Plex Mono nos números (`--f-titulo`, `--f-texto`,
`--f-num` no `:root`). Plex Mono vai até 600: peso acima disso o navegador inventaria um negrito falso, por isso
`font-synthesis-weight:none` no `body`. Botões e campos herdam a fonte da página.

## Login, perfis e o que o banco segura

Desde 19/11/2026 cada pessoa entra com o próprio e-mail e senha (Supabase Auth, o mesmo projeto do
abastecimento: quem já tinha conta lá entra com a mesma senha). O perfil mora em `painel_usuario`
(`lider` ou `auxiliar`). Só a líder vê Lançamentos, Configurações, Usuários e Logs e grava o estado direto;
o auxiliar grava pelas funções do `db/10_` (`painel_demanda_registrar`, `painel_demanda_concluir`,
`painel_ajuste_solicitar`), que conferem dono, data e encerramento no servidor. O `db/12_` tira o acesso
de quem não entrou (anon).

- **Atrasada:** o `pg_cron` roda `painel_marcar_atrasadas()` a cada 10 min. Em andamento que passa do
  encerramento (Configurações, padrão 18:18, horário de Brasília) + 15 min vira Atrasada e não soma hora.
  Só a líder regulariza, com justificativa; o antes e o depois ficam em `regularizado` e o atraso nunca some.
- **Previsto x real:** `previsto` é a hora prevista; `fim` é só o término real. Alerta 6 min antes do previsto:
  janela grande no centro com som curto (se o navegador deixar), fica até a pessoa clicar; dispensada,
  não volta (`painelAlertaFim` no localStorage + chave única do sino).
- **Demanda finalizada é travada:** o auxiliar pede ajuste (`painel_ajuste`), a líder aprova ou recusa.
- **Sino:** `painel_notificacao`, uma linha por destinatário, chave única contra repetição. O resumo diário
  da líder usa a chave `desempenho:<dia>`, então sai uma vez por dia.
- **Dispensas:** `state.dispensas` só mexem no resumo diário; os cálculos do Desempenho ficam como eram.

## Pedidos do Protheus

O banco baixa a aba "RELATÓRIO 0101" sozinho (`pg_cron`, minuto 20 de cada hora) e compara item a item:
nada é apagado, item que some ganha `sumiu_em`. O que a equipe escreve (demanda vinculada, responsável,
justificativa do bloqueio) fica em `painel_pedido_acomp`, separado, e sobrevive a qualquer sincronização.
O endereço da planilha **não fica no repositório**: está em `painel_pedido_config.url_planilha`, gravado à mão.
O vínculo pedido ↔ demanda é manual: a planilha não tem chave que bata com as demandas.

## Estrutura

```
index.html                      o painel inteiro (supabase-js embutido, sem CDN)
db/painel_producao.sql          tabela, histórico, gatilho, RLS e realtime
db/painel_producao_log.sql      log de atividade e presença (append-only)
db/10_usuarios_permissoes.sql   perfis, funções do auxiliar, atrasadas, ajustes, notificações
db/11_pedidos_protheus.sql      sincronização da planilha do Protheus
db/12_bloqueio_anon.sql         fecha a porta para quem não entrou (rodar depois do site no ar)
db/13_admin_unico_senhas.sql    um admin só; só ele gera senha nova para outra pessoa (mínimo de 12)
tools/teste-sincronizacao.js    prova da fusão, extraída do próprio index.html
```

O `tools/teste-sincronizacao.js` não testa uma cópia do código: ele arranca
`nuvemIgual`, `nuvemFundirLista`, `nuvemFundirEstado` e a normalização de
ids de dentro do
`index.html` por nome. Se alguém mexer na fusão e esquecer do teste, o
teste quebra.
