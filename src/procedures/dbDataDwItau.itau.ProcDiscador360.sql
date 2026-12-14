USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcDiscador360]    Script Date: 14/12/2026 14:49:27 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER Procedure [itau].[ProcDiscador360] 
	@DataReprocessamento date = null  /* opcional: reprocessa uma data específica */
as

----------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
	Nome: ProcDiscador360
	Origem: [172.17.1.115].dbDataStoreHouse.geral.CallDialer, misitau.misitau.dbo.TiposOcorrencias, TiposEventos, itau.OcorrenciasAcordo360
	Destino: itau.Discador360
	Estratégia: Incremental do dia (dedup por IdBase + Chave), ligado à foto do dia por CodigoReferencia + CnpjCpf:
				a chamada vai para todos os títulos do devedor na carteira.
	Regras:     Atendimento = tabulação (MotivoFinalizacao) reconhecida como ocorrência/evento no mispan
				CPC         = tabulação com IdClassificacao = 1
				Acordo      = tabulação cujo CodigoOcorrencia está em itau.OcorrenciasAcordo360
    DataCriação: 07/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 23/10/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	31/08/2026 Leonardo Matheus Talarico: Foi modificado a forma como é contabilizado as linhas Origens
	quando carregada na tabela temporária #DiscadorFinal360. Para evitar que as LinhasOrigens fosse sempre carregadas de forma absoluta
	foi colocado um filtro onde deixamos de inserir na temporária linhas que já foram inseridas
	na tabela de destino.

	23/10/2026 João Henrique Cavalheiro Grillo: Adicinado colunas de indicadores (Atendimento, CPC, Acordo).
	
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.Discador360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DataRef date = Coalesce(@DataReprocessamento, Convert(date, Getdate())),
        @Sql nvarchar(max),
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @LinhasDescartadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

/* Inicia o controle de logs */
Exec log.ProcControles
    @TipoLog = 'Execucao',
    @NomeProcedure = @NomeProcedure,
    @StatusExecucao = 'Executando',
    @IdExecucao = @IdExecucao Output;

Begin Try

------------------------------> Validações

Set @Etapa = 'Validacoes';

If not exists (Select 1 From etl.ControleCarga Where NomeTabela = @NomeTabela)
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* As tabelas filhas dependem do IdBase: sem a foto do dia (pan.ProcBase360) não há o que ligar */
If not exists (Select 1 From itau.Base360 Where Data = @DataRef)
    Throw 50006, 'itau.Base360 sem foto do dia: execute itau.ProcBase360 antes.', 1;

------------------------------> Criação de tabelas

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Base

If Object_id('Tempdb..#Base') Is not null Drop table #Base;
Create table #Base (
	IdBase int,
	Data datetime,
	CodigoReferencia smallint,
	IdDevedor int,
	CnpjCpf varchar(14),
	IdTitulo int,
	NumeroContrato varchar(32)
);

--- | Discador

If Object_id('Tempdb..#Discador') Is not null Drop table #Discador;
Create table #Discador (
	Data datetime,
	CodigoReferencia smallint,
	CnpjCpf varchar(14),
	NumeroContrato varchar(20),
	DDD char(2),
	Numero char(9),
	Origem varchar(20),
	Classificacao varchar(32),
	MotivoFinalizacao varchar(256),
	Referencia varchar(32),
	Campanha varchar(56),
	TipoTelefone varchar(32),
	DuracaoChamada int,
	DuracaoFalado int,
	DuracaoTabulando int,
	Chave varchar(256)
);

--- | Discador final

If Object_id('Tempdb..#DiscadorFinal') Is not null Drop table #DiscadorFinal;
Create table #DiscadorFinal (
	IdBase int,
	Data datetime,
	IdDevedor int,
	IdTitulo int,
	DDD char(2),
	Numero char(9),
	Origem varchar(20),
	Classificacao varchar(32),
	MotivoFinalizacao varchar(256),
	Referencia varchar(32),
	Campanha varchar(56),
	TipoTelefone varchar(32),
	DuracaoChamada float,
	DuracaoFalado float,
	DuracaoTabulando float,
	Chave varchar(256),
	Atendimento int,
	CPC int,
	Acordo int
);

--- | Tipos ocorrências

If Object_id('Tempdb..#TiposOcorrencias') Is not null Drop table #TiposOcorrencias;
Create table #TiposOcorrencias (
	TipoOcorrencia varchar(64),
	Atendimento int,
	CPC int,
	Acordo int
);

------------------------------> Insere dados em tabelas

--- | Base

Insert into #Base (
					IdBase,
					Data,
					CodigoReferencia,
					IdDevedor,
					CnpjCpf,
					IdTitulo,
					NumeroContrato
				)
Select
	IdBase,
	Data,
	CodigoReferencia,
	IdDevedor,
	CnpjCpf,
	IdTitulo,
	NumeroContrato
From itau.Base360 With(nolock)
Where
	Data >= @DataRef;

--- | Discador

Set @SQL = N'
Insert into #Discador (
					   Data,
					   CodigoReferencia,
					   CnpjCpf,
					   NumeroContrato,
					   DDD,
					   Numero,
					   Origem,
					   Classificacao,
					   MotivoFinalizacao,
					   Referencia,
					   Campanha,
					   TipoTelefone,
					   DuracaoChamada,
					   DuracaoFalado,
					   DuracaoTabulando,
					   Chave
					  )
Select
	*
From OpenQuery([srv-mis],''
Select
	Inicio_discagem,
	Cliente,
	Cpf_cnpj,
	Contrato,
	Left(Telefone_discado,2) as DDD,
	Right(Telefone_discado,9) as Numero,
	Origem,
	Classificacao,
	Motivo_finalizacao,
	Cobrador,
	Campanha,
	Tipo_telefone,
	Duracao_chamada,
	Duracao_conectado,
	Duracao_wrap_up,
	Itr_key
From dbDataStoreHouse.geral.CallDialer With(nolock)
Where
	Inicio_discagem >= ''''' + Convert(varchar(10), @DataRef, 23) + N'''''
	and Cliente in (771,777,779,799);'')';

Exec sp_executesql @Sql;

--- | Discador final

Insert into #DiscadorFinal (
						IdBase,
						Data,
						IdDevedor,
						IdTitulo,
						DDD,
						Numero,
						Origem,
						Classificacao,
						MotivoFinalizacao,
						Referencia,
						Campanha,
						TipoTelefone,
						DuracaoChamada,
						DuracaoFalado,
						DuracaoTabulando,
						Chave
						)
Select
	b.IdBase,
	a.Data,
	b.IdDevedor,
	b.IdTitulo,
	a.DDD,
	a.Numero,
	a.Origem,
	a.Classificacao,
	a.MotivoFinalizacao,
	a.Referencia,
	a.Campanha,
	a.TipoTelefone,
	Convert(float,a.DuracaoChamada) / 86400 as DuracaoChamada,
	Convert(float,a.DuracaoFalado) / 86400 as DuracaoFalado,
	Convert(float,a.DuracaoTabulando) / 86400 as DuracaoTabulando,
	a.Chave
From #Discador a
Inner join #Base b on a.CodigoReferencia = b.CodigoReferencia
					  and a.CnpjCpf = b.CnpjCpf
Where
	Not exists (
				Select 1
				From 
					dbDataDwItau.itau.Discador360 c With(nolock)
				Where
					b.IdDevedor = c.IdDevedor
					and b.IdTitulo = c.IdTitulo
					and a.Data = c.Data);

Set @LinhasOrigem = @@RowCount;

--- | Tipos Ocorrências

Set @Etapa = 'Carga tipos';

/* CPC, Atendimento e Acordo vêm do cadastro de tipos de ocorrência e evento do misitau.
   Acordo: código da ocorrência cadastrado em itau.OcorrenciasAcordo360 (eventos não têm código, nunca marcam acordo) */
Insert into #TiposOcorrencias
Select
	TipoOcorrencia,
	1 as Atendimento,
	Case when IdClassificacao = 1 then 1 end as CPC,
	Case when CodigoOcorrencia in (123,155,774,1056,1057,817) then 1 end as Acordo
From misitau.misitau.dbo.TiposOcorrencias With(nolock)

union

Select
	TipoEvento,
	1 as Atendimento,
	Case when IdClassificacao = 1 then 1 end as CPC,
	null as Acordo
From misitau.misitau.dbo.TiposEventos With(nolock);

------------------------------> Tratativas

--- | Marcação de tabulações

Update a
Set a.Atendimento = b.Atendimento,
	a.CPC = b.CPC,
	a.Acordo = b.Acordo
From #DiscadorFinal a
Inner join #TiposOcorrencias b on a.MotivoFinalizacao = b.TipoOcorrencia;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

/* Chamadas sem título/devedor na foto do dia (CodigoReferencia + CnpjCpf) não geram IdBase */
Select
    @LinhasDescartadas = Count(*)
From #Discador a
Where
    Not exists (Select 1
                From itau.Base360 b
                Where
                    b.Data = @DataRef
                    and b.CodigoReferencia = a.CodigoReferencia
                    and b.CnpjCpf = a.CnpjCpf);

Begin Transaction;

Insert into dbDataDwItau.itau.Discador360 (
											IdBase,
											Data,
											IdDevedor,
											IdTitulo,
											DDD,
											Numero,
											Origem,
											Classificacao,
											MotivoFinalizacao,
											Referencia,
											Campanha,
											TipoTelefone,
											DuracaoChamada,
											DuracaoFalado,
											DuracaoTabulando,
											Chave,
											Atendimento,
											CPC,
											Acordo
										   )
Select
	IdBase,
	Data,
	IdDevedor,
	IdTitulo,
	DDD,
	Numero,
	Origem,
	Classificacao,
	MotivoFinalizacao,
	Referencia,
	Campanha,
	TipoTelefone,
	DuracaoChamada,
	DuracaoFalado,
	DuracaoTabulando,
	Chave,
	Atendimento,
	CPC,
	Acordo
From #DiscadorFinal a
Where
	Not exists (Select 1
				From dbDataDwItau.itau.Discador360 b With(nolock)
				Where
					a.IdDevedor = b.IdDevedor
					and a.IdTitulo = b.IdTitulo
					and a.Data = b.Data);

Set @LinhasInseridas = @@RowCount;

--- | Atualiza o controle de carga na mesma transação (dado e controle andam juntos)

Update etl.ControleCarga
Set UltimaDataAtualizacao = Case
                                when @DataRef > Isnull(Convert(date, UltimaDataAtualizacao), '19000101')
                                then Convert(datetime2(3), @DataRef)
                                else UltimaDataAtualizacao
                            end,
    DataUltimaCarga = Getdate(),
    IdUltimaExecucao = @IdExecucao
Where
    NomeTabela = @NomeTabela;

Commit Transaction;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria (LinhasTotaisDestino é calculado pela log.ProcControles) */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = '[srv-mis].dbDataStoreHouse.geral.CallDialer',
    @NomeTabelaDestino = @NomeTabela,
    @LinhasOrigem = @LinhasOrigem,
    @LinhasInseridas = @LinhasInseridas,
    @LinhasAtualizadas = @LinhasAtualizadas,
    @LinhasDescartadas = @LinhasDescartadas;

/* Finaliza execução controles de log concluido */
Exec log.ProcControles
    @TipoLog = 'Atualizacao',
    @IdExecucao = @IdExecucao,
    @StatusExecucao = 'Concluida';

End Try
Begin Catch

    If @@Trancount > 0 Rollback Transaction;

    Select
        @MensagemErro = Error_message(),
        @NumeroErro = Error_number(),
        @LinhaErro = Error_line();

    /* Finalizacao execução de log erro */
    Exec log.ProcControles
        @TipoLog = 'Atualizacao',
        @IdExecucao = @IdExecucao,
        @StatusExecucao = 'Erro';

    /* Execução log erro */
    Exec log.ProcControles
        @TipoLog = 'Erro',
        @IdExecucao = @IdExecucao,
        @NomeProcedure = @NomeProcedure,
        @MensagemErro = @MensagemErro,
        @NumeroErro = @NumeroErro,
        @LinhaErro = @LinhaErro,
        @EtapaErro = @Etapa;

    /* Propaga o erro: o orquestrador precisa saber que falhou */
    Throw;

End Catch;