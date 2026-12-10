begin;
alter table public.agendamentos add column motivo text check (motivo in ('Anuência','Desbloqueio','Anuência e desbloqueio'));
drop function public.criar_agendamento(uuid,uuid,text,text,text,text,date,time,text,boolean,integer,boolean);
create or replace function public.criar_agendamento(
 p_operacao_id uuid,p_empresa_id uuid,p_nome text,p_cpf text,p_telefone text,
 p_proposta text,p_data date,p_hora time,p_observacoes text default null,
 p_confirmar_lotacao boolean default false,p_contagem_confirmada integer default null,
 p_confirmar_duplicidade boolean default false, p_motivo text default null
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare c record; v_id uuid; v_cpf text; v_qtd integer; v_dup boolean;
begin
 select * into c from public.ieva_contexto() limit 1;
 if c.perfil not in ('ADMIN_GERAL','ADMIN_EMPRESA','PARCEIRO') or c.perfil is null then raise exception 'Acesso negado'; end if;
 if p_empresa_id is null or (c.perfil<>'ADMIN_GERAL' and p_empresa_id is distinct from c.empresa_id)
    or not exists(select 1 from public.empresas e where e.id=p_empresa_id and e.ativa) then raise exception 'Empresa inválida'; end if;
 if p_operacao_id is null then raise exception 'ID da operação obrigatório'; end if;
 -- Serialização por operação também protege retries idempotentes em paralelo.
 perform pg_advisory_xact_lock(hashtextextended(p_operacao_id::text,790));
 select id into v_id from public.agendamentos where operacao_id=p_operacao_id;
 if found then
  if not exists(select 1 from public.agendamentos where id=v_id and criado_por_usuario_id=auth.uid()) then raise exception 'Operação não autorizada'; end if;
  return jsonb_build_object('situacao','OK','id',v_id,'ja_existia',true);
 end if;
 if p_motivo is null or p_motivo not in ('Anuência','Desbloqueio','Anuência e desbloqueio') then raise exception 'Motivo inválido ou obrigatório'; end if;
 v_cpf:=regexp_replace(coalesce(p_cpf,''),'[^0-9]','','g');
 if not public.ieva_cpf_valido(v_cpf) then raise exception 'CPF inválido'; end if;
 if length(btrim(coalesce(p_nome,'')))<2 or length(btrim(coalesce(p_proposta,'')))<1 then raise exception 'Nome/proposta obrigatórios'; end if;
 if length(regexp_replace(coalesce(p_telefone,''),'[^0-9]','','g')) not between 10 and 13 then raise exception 'Telefone inválido'; end if;
 if p_data is null or p_hora is null or extract(minute from p_hora)::int%15<>0 or extract(second from p_hora)<>0 or
    (p_data+p_hora) <= (now() at time zone 'America/Sao_Paulo') then raise exception 'Data/hora inválida ou passada'; end if;
 perform public.ieva_slot_lock(p_data,p_hora);
 v_qtd:=public.ieva_contagem(p_data,p_hora);
 -- CPF duplicado validado na própria empresa para minimizar dados cross-tenant.
 v_dup:=exists(select 1 from public.agendamentos where empresa_id=p_empresa_id and cliente_cpf=v_cpf and data_atendimento=p_data
  and status <> 'CANCELADO');
 if (v_qtd>=5 and (not p_confirmar_lotacao or p_contagem_confirmada is distinct from v_qtd))
    or (v_dup and not p_confirmar_duplicidade) then
  return jsonb_build_object('situacao','CONFIRMACAO_NECESSARIA','ocupacao',v_qtd,'aviso_lotacao',v_qtd>=5,'cpf_duplicado',v_dup);
 end if;
 insert into public.agendamentos(empresa_id,responsavel_usuario_id,criado_por_usuario_id,cliente_nome,cliente_cpf,
 cliente_telefone,numero_proposta,data_atendimento,hora_atendimento,observacoes,operacao_id,motivo)
 values(p_empresa_id,auth.uid(),auth.uid(),btrim(p_nome),v_cpf,btrim(p_telefone),btrim(p_proposta),p_data,p_hora,p_observacoes,p_operacao_id,p_motivo)
 returning id into v_id;
 insert into public.historico_agendamentos(agendamento_id,usuario_id,tipo_evento,dados_novos)
 values(v_id,auth.uid(),'CRIACAO',jsonb_build_object('data',p_data,'hora',p_hora,'status','AGENDADO','motivo',p_motivo));
 perform public.ieva_movimentar_estatistica(p_data,p_empresa_id,auth.uid(),p_hora,'AGENDADO',1);
 perform public.ieva_notificar(v_id,p_empresa_id,'CRIACAO');
 insert into public.auditoria(usuario_id,empresa_id,tipo_acao,recurso_tipo,recurso_id) values(auth.uid(),p_empresa_id,'CRIACAO','AGENDAMENTO',v_id);
 return jsonb_build_object('situacao','OK','id',v_id,'ja_existia',false);
end; $$;


revoke all on function public.criar_agendamento(uuid,uuid,text,text,text,text,date,time,text,boolean,integer,boolean,text) from public, anon, authenticated;
grant execute on function public.criar_agendamento(uuid,uuid,text,text,text,text,date,time,text,boolean,integer,boolean,text) to authenticated;
notify pgrst, 'reload schema';
commit;
