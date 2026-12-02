-- =====================================================================
-- Sistema de Controle do Efetivo (DGP/CBMPE) — versão 1.7
--   1. Pecúlio: permissão própria (perfil.pode_importar_peculio) para importar a planilha do pecúlio,
--      com comparação campo a campo antes de gravar (peculio_comparar) e gravação só do que foi
--      confirmado (peculio_aplicar). Mudança de OME vira transferência registrada; militar novo vira inclusão.
--   2. Férias:
--      * publicação (Nota/BGE) deixa de ser obrigatória na inclusão e na homologação; pode ser
--        informada depois (ferias_informar_publicacao);
--      * reprogramação excepcional de férias em curso (tipo EXCEPCIONAL), sempre registrada como exceção;
--      * gozo em acúmulo até 31/12 do 2º ano seguinte ao exercício (art. 6º): alerta, não bloqueio,
--        fora da proposta do PAF; depois disso continua bloqueado.
--   3. Aniversariantes do dia (função aniversariantes), respeitando o que cada usuário pode ver.
-- Requer a versão 1.6. Uma transação; não apaga dados. Para desfazer: supabase/reverter_1_7.sql
-- =====================================================================
set client_min_messages = warning;
begin;

do $$ begin
  if not exists (select 1 from versao_sistema where versao = '1.6') then
    raise exception 'Aplique antes o 20261225000000_versao_1_6.sql (versão 1.6).';
  end if;
  if exists (select 1 from versao_sistema where versao = '1.7') then
    raise exception 'A versão 1.7 já está aplicada neste banco: nada a fazer.';
  end if;
end $$;

insert into versao_sistema (versao) values ('1.7');

create or replace function pg_temp.trocar(p_funcao text, p_de text, p_para text) returns void
language plpgsql as $$
declare d text;
begin
  if to_regproc(p_funcao) is null then raise exception 'Função % não encontrada (ou duplicada).', p_funcao; end if;
  d := pg_get_functiondef(to_regproc(p_funcao));
  if position(p_de in d) = 0 then
    raise exception 'Função %: trecho esperado não encontrado. Nada foi alterado.', p_funcao;
  end if;
  execute replace(d, p_de, p_para);
end $$;

-- =====================================================================
-- 1. PECÚLIO
-- =====================================================================
alter table perfil add column if not exists pode_importar_peculio boolean not null default false;
comment on column perfil.pode_importar_peculio is
  'Pode importar a planilha do pecúlio (atualiza posto, OME, antiguidade e outros dados oficiais). Só vale para perfis DGP/ADMIN.';

select pg_temp.trocar('meu_contexto',
  $x$'deve_trocar_senha', p.deve_trocar_senha,$x$,
  $x$'deve_trocar_senha', p.deve_trocar_senha,
    'pode_importar_peculio', (p.pode_importar_peculio and p.papel in ('ADMIN', 'DGP')),$x$);

-- a lista de usuários (Administração) passa a mostrar a permissão (coluna nova no fim da view)
do $$
declare d text;
begin
  d := pg_get_viewdef('v_perfil'::regclass);
  if position('AS omes_siglas' in d) = 0 then raise exception 'v_perfil: formato inesperado.'; end if;
  d := regexp_replace(d, ';\s*$', '');
  d := replace(d, 'AS omes_siglas', 'AS omes_siglas, p.pode_importar_peculio');
  execute 'create or replace view v_perfil with (security_invoker = on) as ' || d;
end $$;

create or replace function pode_importar_peculio() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from perfil where id = auth.uid() and ativo and pode_importar_peculio and papel in ('ADMIN', 'DGP'))
$$;

alter table referencia_importacao drop constraint if exists referencia_importacao_tipo_check;
alter table referencia_importacao add constraint referencia_importacao_tipo_check check (tipo in ('QOD', 'ALMANAQUE', 'PAF', 'PECULIO'));

-- Compara as linhas lidas da planilha com o cadastro. Nada é gravado.
--   p_linhas: [{linha, matricula, posto_id, quadro_sigla, ome_id, nome, nome_guerra, numero_funcional, sexo,
--               orgao_cessao, ordem_antiguidade, ano_ingresso, data_nascimento, data_ingresso, data_promocao}]
--   p_presentes: colunas que existem na planilha. Célula vazia não apaga dado (exceto órgão de cessão,
--               em que vazio quer dizer "no CBMPE").
create or replace function peculio_comparar(p_linhas jsonb, p_presentes text[]) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  if not pode_importar_peculio() then
    raise exception 'Importar o pecúlio exige a permissão "Pode importar o pecúlio" (Administração > Usuários).';
  end if;
  with l as (
    select x.linha, trim(x.matricula) as matricula, x.posto_id, nullif(upper(trim(x.quadro_sigla)), '') as quadro_sigla, x.ome_id,
           nullif(upper(regexp_replace(trim(coalesce(x.nome, '')), '\s+', ' ', 'g')), '') as nome,
           nullif(upper(trim(coalesce(x.nome_guerra, ''))), '') as nome_guerra,
           nullif(trim(coalesce(x.numero_funcional, '')), '') as numero_funcional,
           nullif(left(upper(trim(coalesce(x.sexo, ''))), 1), '') as sexo,
           case when upper(trim(coalesce(x.orgao_cessao, ''))) in ('', 'CBMPE') then null else upper(trim(x.orgao_cessao)) end as orgao_cessao,
           x.ordem_antiguidade, x.ano_ingresso, x.data_nascimento, x.data_ingresso, x.data_promocao
    from jsonb_to_recordset(coalesce(p_linhas, '[]')) as x(linha int, matricula text, posto_id smallint, quadro_sigla text, ome_id int,
         nome text, nome_guerra text, numero_funcional text, sexo text, orgao_cessao text, ordem_antiguidade int,
         ano_ingresso smallint, data_nascimento date, data_ingresso date, data_promocao date)
    where coalesce(trim(x.matricula), '') <> ''
  ),
  dup as (select matricula from l group by matricula having count(*) > 1),
  par as (
    select l.*, m.id as militar_id, m.situacao::text as situacao_atual,
           m.nome as m_nome, m.posto_id as m_posto, m.ome_id as m_ome, m.data_ingresso as m_data_ingresso,
           m.quadro_sigla as m_quadro, m.nome_guerra as m_guerra, m.numero_funcional as m_nfunc, m.sexo as m_sexo,
           m.orgao_cessao as m_orgao, m.ordem_antiguidade as m_antig, m.ano_ingresso as m_ano,
           m.data_nascimento as m_nasc, m.data_promocao as m_promo
    from l left join militar m on m.matricula = l.matricula
    where l.matricula not in (select matricula from dup)
  ),
  dif as (
    select p.militar_id, d.ordem, d.campo, d.antes, d.depois
    from par p
    cross join lateral (values
      (1, 'posto_id', p.m_posto::text, p.posto_id::text),
      (2, 'quadro_sigla', p.m_quadro, p.quadro_sigla),
      (3, 'ome_id', p.m_ome::text, p.ome_id::text),
      (4, 'ordem_antiguidade', p.m_antig::text, p.ordem_antiguidade::text),
      (5, 'nome', p.m_nome, p.nome),
      (6, 'nome_guerra', p.m_guerra, p.nome_guerra),
      (7, 'numero_funcional', p.m_nfunc, p.numero_funcional),
      (8, 'sexo', p.m_sexo, p.sexo),
      (9, 'orgao_cessao', p.m_orgao, p.orgao_cessao),
      (10, 'data_nascimento', p.m_nasc::text, p.data_nascimento::text),
      (11, 'data_ingresso', p.m_data_ingresso::text, p.data_ingresso::text),
      (12, 'ano_ingresso', p.m_ano::text, case when p.m_data_ingresso is null then p.ano_ingresso::text end),
      (13, 'data_promocao', p.m_promo::text, p.data_promocao::text)
    ) d(ordem, campo, antes, depois)
    where p.militar_id is not null and p.situacao_atual = 'ATIVO'
      and d.campo = any (coalesce(p_presentes, '{}'))
      and (d.depois is not null or d.campo = 'orgao_cessao')
      and d.antes is distinct from d.depois
  ),
  txt as (
    select f.*,
      case f.campo when 'posto_id' then (select sigla from posto_graduacao where id = f.antes::smallint)
                   when 'ome_id' then (select sigla from ome where id = f.antes::int)
                   when 'data_nascimento' then to_char(f.antes::date, 'DD/MM/YYYY')
                   when 'data_ingresso' then to_char(f.antes::date, 'DD/MM/YYYY')
                   when 'data_promocao' then to_char(f.antes::date, 'DD/MM/YYYY')
                   else f.antes end as antes_txt,
      case f.campo when 'posto_id' then (select sigla from posto_graduacao where id = f.depois::smallint)
                   when 'ome_id' then (select sigla from ome where id = f.depois::int)
                   when 'data_nascimento' then to_char(f.depois::date, 'DD/MM/YYYY')
                   when 'data_ingresso' then to_char(f.depois::date, 'DD/MM/YYYY')
                   when 'data_promocao' then to_char(f.depois::date, 'DD/MM/YYYY')
                   else f.depois end as depois_txt
    from dif f
  )
  select jsonb_build_object(
    'total_linhas', (select count(*) from l),
    'iguais', (select count(*) from par p where p.militar_id is not null and p.situacao_atual = 'ATIVO'
                 and not exists (select 1 from dif where dif.militar_id = p.militar_id)),
    'alteracoes', coalesce((
      select jsonb_agg(jsonb_build_object(
               'militar_id', m.id, 'matricula', m.matricula, 'nome', m.nome, 'nome_guerra', m.nome_guerra,
               'posto', pg.sigla, 'ome', o.sigla, 'posto_ordem', pg.ordem, 'antiguidade', m.ordem_antiguidade,
               'campos', (select jsonb_agg(jsonb_build_object('campo', t.campo, 'antes', t.antes, 'depois', t.depois,
                                                               'antes_txt', t.antes_txt, 'depois_txt', t.depois_txt) order by t.ordem)
                          from txt t where t.militar_id = m.id))
             order by o.ordem, o.sigla, pg.ordem, m.ordem_antiguidade nulls last, m.nome)
      from militar m join posto_graduacao pg on pg.id = m.posto_id join ome o on o.id = m.ome_id
      where m.id in (select militar_id from dif)), '[]'),
    'novos', coalesce((
      select jsonb_agg(jsonb_build_object('linha', p.linha, 'matricula', p.matricula, 'nome', p.nome, 'nome_guerra', p.nome_guerra,
               'posto_id', p.posto_id, 'posto', pg.sigla, 'quadro_sigla', p.quadro_sigla, 'ome_id', p.ome_id, 'ome', o.sigla,
               'numero_funcional', p.numero_funcional, 'sexo', p.sexo, 'orgao_cessao', p.orgao_cessao,
               'ordem_antiguidade', p.ordem_antiguidade, 'ano_ingresso', p.ano_ingresso, 'data_nascimento', p.data_nascimento,
               'data_ingresso', p.data_ingresso, 'data_promocao', p.data_promocao,
               'problema', case when not matricula_valida(p.matricula) then 'Matrícula inválida (dígito verificador)'
                                when p.posto_id is null then 'Posto/graduação não reconhecido'
                                when p.ome_id is null then 'OME não reconhecida'
                                when p.nome is null then 'Sem nome' end)
             order by p.linha)
      from par p left join posto_graduacao pg on pg.id = p.posto_id left join ome o on o.id = p.ome_id
      where p.militar_id is null), '[]'),
    'fora_de_servico', coalesce((
      select jsonb_agg(jsonb_build_object('militar_id', p.militar_id, 'matricula', p.matricula, 'nome', p.m_nome,
               'situacao', p.situacao_atual) order by p.linha)
      from par p where p.militar_id is not null and p.situacao_atual <> 'ATIVO'), '[]'),
    'duplicadas', coalesce((select jsonb_agg(matricula order by matricula) from dup), '[]'),
    'ausentes', coalesce((
      select jsonb_agg(jsonb_build_object('militar_id', m.id, 'matricula', m.matricula, 'nome', m.nome,
               'posto', pg.sigla, 'ome', o.sigla) order by o.ordem, o.sigla, pg.ordem, m.nome)
      from militar m join posto_graduacao pg on pg.id = m.posto_id join ome o on o.id = m.ome_id
      where m.situacao = 'ATIVO' and m.matricula not in (select matricula from l)), '[]')
  ) into v;
  return v;
end $$;

-- Grava só o que foi conferido e confirmado.
--   p_alteracoes: [{militar_id, campos: {campo: valor_novo, ...}}]  (valores como vieram de peculio_comparar)
--   p_novos:      [{matricula, nome, posto_id, quadro_sigla, ome_id, ...}]  (militares que não estavam cadastrados)
create or replace function peculio_aplicar(p_referencia date, p_documento text, p_alteracoes jsonb, p_novos jsonb default '[]')
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  a jsonb; c jsonb; n jsonb; v_m militar; v_doc text; v_id uuid; k text;
  v_alt integer := 0; v_transf integer := 0; v_promo integer := 0; v_incl integer := 0; v_campos jsonb := '{}';
  permitidos text[] := array['posto_id', 'quadro_sigla', 'ome_id', 'ordem_antiguidade', 'nome', 'nome_guerra', 'numero_funcional',
                             'sexo', 'orgao_cessao', 'data_nascimento', 'data_ingresso', 'ano_ingresso', 'data_promocao'];
begin
  if not pode_importar_peculio() then
    raise exception 'Importar o pecúlio exige a permissão "Pode importar o pecúlio" (Administração > Usuários).';
  end if;
  if p_referencia is null then raise exception 'Informe a data do pecúlio.'; end if;
  if p_referencia > current_date then raise exception 'A data do pecúlio não pode ser futura.'; end if;
  v_doc := 'Pecúlio de ' || to_char(p_referencia, 'DD/MM/YYYY') || coalesce(' · ' || nullif(trim(coalesce(p_documento, '')), ''), '');
  perform set_config('app.origem', 'peculio', true);

  for a in select * from jsonb_array_elements(coalesce(p_alteracoes, '[]')) loop
    c := coalesce(a->'campos', '{}');
    for k in select jsonb_object_keys(c) loop
      if not (k = any (permitidos)) then raise exception 'Campo % não pode ser atualizado pelo pecúlio.', k; end if;
      v_campos := jsonb_set(v_campos, array[k], to_jsonb(coalesce((v_campos->>k)::int, 0) + 1));
    end loop;
    if c = '{}' then continue; end if;
    select * into v_m from militar where id = (a->>'militar_id')::uuid for update;
    if v_m.id is null then raise exception 'Militar % não encontrado.', a->>'militar_id'; end if;
    if v_m.situacao <> 'ATIVO' then raise exception 'Militar % não está ativo: não foi atualizado.', v_m.matricula; end if;

    -- mudança de OME = transferência registrada (a seção da OME antiga deixa de valer)
    if c ? 'ome_id' and (c->>'ome_id')::int is distinct from v_m.ome_id then
      if not exists (select 1 from ome where id = (c->>'ome_id')::int and ativo) then
        raise exception 'OME % não existe ou está inativa (matrícula %).', c->>'ome_id', v_m.matricula;
      end if;
      perform set_config('app.movimentacao', 'on', true);
      update militar set ome_id = (c->>'ome_id')::int, secao_id = null where id = v_m.id;
      perform set_config('app.movimentacao', '', true);
      insert into movimentacao (militar_id, tipo, ome_origem_id, ome_destino_id, data, documento, observacao, registrado_por)
      values (v_m.id, 'TRANSFERENCIA', v_m.ome_id, (c->>'ome_id')::int, p_referencia, v_doc, 'Atualização pelo pecúlio', auth.uid());
      v_transf := v_transf + 1;
    end if;
    if c ? 'posto_id' and (c->>'posto_id')::smallint is distinct from v_m.posto_id then v_promo := v_promo + 1; end if;

    update militar set
      posto_id          = case when c ? 'posto_id' then (c->>'posto_id')::smallint else posto_id end,
      quadro_sigla      = case when c ? 'quadro_sigla' then nullif(c->>'quadro_sigla', '') else quadro_sigla end,
      -- antiguidade do posto antigo não vale no novo: sem número no pecúlio, fica para o almanaque
      ordem_antiguidade = case when c ? 'ordem_antiguidade' then (c->>'ordem_antiguidade')::int
                               when c ? 'posto_id' and (c->>'posto_id')::smallint is distinct from posto_id then null
                               else ordem_antiguidade end,
      nome              = case when c ? 'nome' then c->>'nome' else nome end,
      nome_guerra       = case when c ? 'nome_guerra' then c->>'nome_guerra' else nome_guerra end,
      numero_funcional  = case when c ? 'numero_funcional' then c->>'numero_funcional' else numero_funcional end,
      sexo              = case when c ? 'sexo' then c->>'sexo' else sexo end,
      orgao_cessao      = case when c ? 'orgao_cessao' then c->>'orgao_cessao' else orgao_cessao end,
      data_nascimento   = case when c ? 'data_nascimento' then (c->>'data_nascimento')::date else data_nascimento end,
      data_ingresso     = case when c ? 'data_ingresso' then (c->>'data_ingresso')::date else data_ingresso end,
      ano_ingresso      = case when c ? 'ano_ingresso' and data_ingresso is null then (c->>'ano_ingresso')::smallint else ano_ingresso end,
      data_promocao     = case when c ? 'data_promocao' then (c->>'data_promocao')::date else data_promocao end
    where id = v_m.id;
    v_alt := v_alt + 1;
  end loop;

  for n in select * from jsonb_array_elements(coalesce(p_novos, '[]')) loop
    if exists (select 1 from militar where matricula = trim(n->>'matricula')) then
      raise exception 'Matrícula % já está cadastrada.', n->>'matricula';
    end if;
    if not matricula_valida(trim(n->>'matricula')) then raise exception 'Matrícula % inválida.', n->>'matricula'; end if;
    if (n->>'posto_id') is null or (n->>'ome_id') is null or coalesce(trim(n->>'nome'), '') = '' then
      raise exception 'Matrícula %: faltam posto, OME ou nome para incluir.', n->>'matricula';
    end if;
    insert into militar (matricula, nome, nome_guerra, posto_id, quadro_sigla, ome_id, situacao, ordem_antiguidade,
                         numero_funcional, sexo, orgao_cessao, data_nascimento, data_ingresso, ano_ingresso, data_promocao)
    values (trim(n->>'matricula'), n->>'nome', nullif(n->>'nome_guerra', ''), (n->>'posto_id')::smallint, nullif(n->>'quadro_sigla', ''),
            (n->>'ome_id')::int, 'ATIVO', (n->>'ordem_antiguidade')::int, nullif(n->>'numero_funcional', ''),
            nullif(n->>'sexo', ''), nullif(n->>'orgao_cessao', ''), (n->>'data_nascimento')::date, (n->>'data_ingresso')::date,
            (n->>'ano_ingresso')::smallint, (n->>'data_promocao')::date)
    returning id into v_id;
    insert into movimentacao (militar_id, tipo, ome_destino_id, data, documento, observacao, registrado_por)
    values (v_id, 'INCLUSAO', (n->>'ome_id')::int, p_referencia, v_doc, 'Incluído pelo pecúlio', auth.uid());
    v_incl := v_incl + 1;
  end loop;

  insert into referencia_importacao (tipo, referencia, documento, resumo)
  values ('PECULIO', p_referencia, nullif(trim(coalesce(p_documento, '')), ''),
          jsonb_build_object('militares_atualizados', v_alt, 'transferencias', v_transf, 'mudancas_de_posto', v_promo,
                             'inclusoes', v_incl, 'campos', v_campos));
  return jsonb_build_object('militares_atualizados', v_alt, 'transferencias', v_transf, 'mudancas_de_posto', v_promo,
                            'inclusoes', v_incl, 'campos', v_campos);
end $$;

revoke execute on function pode_importar_peculio() from public, anon;
grant execute on function pode_importar_peculio() to authenticated, service_role;
revoke execute on function peculio_comparar(jsonb, text[]) from public, anon;
grant execute on function peculio_comparar(jsonb, text[]) to authenticated, service_role;
revoke execute on function peculio_aplicar(date, text, jsonb, jsonb) from public, anon;
grant execute on function peculio_aplicar(date, text, jsonb, jsonb) to authenticated, service_role;

-- =====================================================================
-- 2. FÉRIAS
-- =====================================================================
-- 2.1 reprogramação excepcional de férias em curso
alter table ferias_reprogramacao drop constraint if exists ferias_reprogramacao_tipo_check;
alter table ferias_reprogramacao add constraint ferias_reprogramacao_tipo_check
  check (tipo in ('A_PEDIDO', 'DE_OFICIO', 'OBRIGATORIA', 'INTERRUPCAO', 'EXCEPCIONAL'));

select pg_temp.trocar('ferias_reprogramar',
  $x$if p_tipo not in ('A_PEDIDO', 'DE_OFICIO', 'OBRIGATORIA', 'INTERRUPCAO') then$x$,
  $x$if p_tipo not in ('A_PEDIDO', 'DE_OFICIO', 'OBRIGATORIA', 'INTERRUPCAO', 'EXCEPCIONAL') then$x$);
select pg_temp.trocar('ferias_reprogramar',
  $x$if p_tipo = 'INTERRUPCAO' then$x$,
  $x$if p_tipo in ('INTERRUPCAO', 'EXCEPCIONAL') then$x$);
select pg_temp.trocar('ferias_reprogramar',
  $x$coalesce(p_novos, '[]'), case when ferias_bloqueios(v_ver) > 0 then trim(p_excecao) end, v_ver,$x$,
  $x$coalesce(p_novos, '[]'),
          case when p_tipo = 'EXCEPCIONAL' then coalesce(nullif(trim(coalesce(p_excecao, '')), ''), 'Reprogramação excepcional de férias em curso')
               when ferias_bloqueios(v_ver) > 0 then trim(p_excecao) end, v_ver,$x$);

-- 2.2 homologação: tipo EXCEPCIONAL como a interrupção, e publicação (BGE) opcional
select pg_temp.trocar('ferias_decidir_reprogramacao',
  $x$if s.tipo = 'INTERRUPCAO' then$x$,
  $x$if s.tipo in ('INTERRUPCAO', 'EXCEPCIONAL') then$x$);
select pg_temp.trocar('ferias_decidir_reprogramacao',
  $x$  if coalesce(trim(p_publicacao), '') = '' then raise exception 'Informe a publicação da homologação (BGE nº).'; end if;
$x$, '');
select pg_temp.trocar('ferias_decidir_reprogramacao',
  $x$'Interrompida em ' || to_char(s.interrupcao_em, 'DD/MM/YYYY') || ': ' || s.motivo$x$,
  $x$'Interrompida em ' || to_char(s.interrupcao_em, 'DD/MM/YYYY') || coalesce(': ' || s.motivo, '')
             || case when s.tipo = 'EXCEPCIONAL' then ' (reprogramação excepcional de férias em curso)' else '' end$x$);
select pg_temp.trocar('ferias_decidir_reprogramacao',
  $x$s.processo_sei, trim(p_publicacao), s.id);$x$,
  $x$s.processo_sei, nullif(trim(coalesce(p_publicacao, '')), ''), s.id);$x$);
select pg_temp.trocar('ferias_decidir_reprogramacao',
  $x$publicacao_dgp = trim(p_publicacao),$x$,
  $x$publicacao_dgp = nullif(trim(coalesce(p_publicacao, '')), ''),$x$);
select pg_temp.trocar('ferias_reprogramar_homologar',
  $x$  if coalesce(trim(p_publicacao_dgp), '') = '' then raise exception 'Informe a publicação da homologação (BGE nº).'; end if;
$x$, '');

-- 2.3 inclusão: publicação e SEI opcionais (a publicação pode ser informada depois)
select pg_temp.trocar('ferias_incluir',
  $x$  if v_ex.situacao = 'PUBLICADO' and coalesce(trim(p_publicacao), '') = '' and coalesce(trim(p_processo), '') = '' then
    raise exception 'PAF % já publicado: informe a publicação (BGE/Nota) ou o processo SEI da inclusão.', p_exercicio;
  end if;
$x$, '');

-- 2.4 gozo em acúmulo (art. 6º): depois de 31/12/N+1 e até 31/12/N+2 é alerta (fora da proposta do PAF)
select pg_temp.trocar('ferias_verificar',
  $x$    if v_i < v_ini_jan or v_f > v_fim_jan then
      r := r || jsonb_build_object('codigo', 'janela', 'nivel', 'bloqueio',$x$,
  $x$    if v_i >= v_ini_jan and v_f > v_fim_jan and v_f <= make_date(p_exercicio + 2, 12, 31) and p_tipo <> 'PAF' then
      r := r || jsonb_build_object('codigo', 'acumulo_prazo', 'nivel', 'alerta',
        'msg', v_txt || ': depois de 31/12/' || (p_exercicio + 1) || ', em acúmulo (art. 6º). Só nos casos do art. 10, até 2 períodos; o gozo vai até 31/12/'
               || (p_exercicio + 2) || ' e fica registrado.');
    elsif v_i < v_ini_jan or v_f > v_fim_jan then
      r := r || jsonb_build_object('codigo', 'janela', 'nivel', 'bloqueio',$x$);

-- 2.5 publicação informada depois (inclusão, reprogramação ou não gozada sem BGE)
create or replace function ferias_informar_publicacao(p_publicacao text, p_periodos uuid[] default '{}', p_reprogramacao uuid default null)
returns integer
language plpgsql security definer set search_path = public as $$
declare n integer := 0; k integer;
begin
  if not e_gestao_global() then raise exception 'Somente a DGP registra publicações de férias.'; end if;
  if coalesce(trim(p_publicacao), '') = '' then raise exception 'Informe a publicação (Nota ou BGE).'; end if;
  perform set_config('app.ferias', 'on', true);
  if p_reprogramacao is not null then
    update ferias_reprogramacao set publicacao_dgp = trim(p_publicacao)
     where id = p_reprogramacao and status = 'HOMOLOGADA' and publicacao_dgp is null;
    update ferias_periodo set publicacao = trim(p_publicacao), atualizado_em = now()
     where reprogramacao_id = p_reprogramacao and origem = 'REPROGRAMACAO' and publicacao is null;
    get diagnostics n = row_count;
  end if;
  if cardinality(coalesce(p_periodos, '{}')) > 0 then
    update ferias_periodo set publicacao = trim(p_publicacao), atualizado_em = now()
     where id = any (p_periodos) and publicacao is null and situacao in ('PROGRAMADA', 'INTERROMPIDA', 'NAO_GOZADA');
    get diagnostics k = row_count;
    n := n + k;
  end if;
  return n;
end $$;
revoke execute on function ferias_informar_publicacao(text, uuid[], uuid) from public, anon;
grant execute on function ferias_informar_publicacao(text, uuid[], uuid) to authenticated, service_role;

-- =====================================================================
-- 3. ANIVERSARIANTES (só dia e mês; a idade não é mostrada)
--    Roda com as permissões de quem pergunta: cada um vê só as OMEs que já enxerga.
-- =====================================================================
create or replace function aniversariantes(p_dias integer default 0, p_ome integer default null)
returns table (militar_id uuid, matricula text, nome text, nome_guerra text, posto text, posto_ordem smallint,
               ome_id integer, ome_sigla text, dia date)
language sql stable security invoker set search_path = public as $$
  with d as (select (current_date + g)::date as dia from generate_series(0, greatest(0, least(coalesce(p_dias, 0), 31))) g)
  select m.id, m.matricula, m.nome, m.nome_guerra, trim(pg.sigla || coalesce(' ' || m.quadro_sigla, '')), pg.ordem,
         m.ome_id, o.sigla, d.dia
  from militar m
  join posto_graduacao pg on pg.id = m.posto_id
  join ome o on o.id = m.ome_id
  join d on extract(month from d.dia) = extract(month from m.data_nascimento)
        and (extract(day from d.dia) = extract(day from m.data_nascimento)
             -- 29/02 em ano não bissexto: comemora em 28/02
             or (extract(month from m.data_nascimento) = 2 and extract(day from m.data_nascimento) = 29
                 and extract(day from d.dia) = 28
                 and extract(day from (make_date(extract(year from d.dia)::int, 3, 1) - 1)) = 28))
  where m.situacao = 'ATIVO' and m.data_nascimento is not null
    and (p_ome is null or m.ome_id = any (omes_com_subordinadas(array[p_ome])))
  order by d.dia, o.ordem, o.sigla, pg.ordem, m.ordem_antiguidade nulls last, m.nome
$$;
revoke execute on function aniversariantes(integer, integer) from public, anon;
grant execute on function aniversariantes(integer, integer) to authenticated, service_role;

update catalogo_campo set observacao = concat_ws(' ', nullif(observacao, ''), 'Usada nos aniversariantes do painel (só dia e mês, sem idade).')
 where campo = 'Data de nascimento' and coalesce(observacao, '') not ilike '%aniversariantes%';

commit;
notify pgrst, 'reload schema';
select 'Versão 1.7 aplicada com sucesso' as resultado;
