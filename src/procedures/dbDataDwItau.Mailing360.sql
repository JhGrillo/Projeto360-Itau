USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcMailing360]    Script Date: 14/12/2026 14:51:11 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [itau].[ProcMailing360] 
	@DataReprocessamento date = null  /* opcional: reprocessa uma data específica */
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
	Nome: ProcBaseMailing360
	Origem: misitau.misitau.dbo.Mailing, Carteiras + itau.Base360
	Destino: itau.Mailing360
	Estratégia: Incremental do dia (insere novos IdBase, atualiza IdRetirada). Devedor com vários registros no mailing
				é ativo se algum estiver ativo.
    DataCriação: 29/10/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.BaseMailing360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DataRef date = Coalesce(@DataReprocessamento, Convert(date, Getdate())),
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

------------------------------> Validação do controle de carga

Set @Etapa = 'Validacao do controle de carga';

If not exists (Select 1 From etl.ControleCarga Where NomeTabela = @NomeTabela)
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

------------------------------> Validação da foto do dia

Set @Etapa = 'Validacao da foto do dia';

/* As tabelas filhas dependem do IdBase: sem a foto do dia (pan.ProcBase360) não há o que ligar */
If not exists (Select 1 From itau.Base360 Where Data = @DataRef)
    Throw 50006, 'itau.Base360 sem foto do dia: execute itau.ProcBase360 antes.', 1;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criação das tabelas temporarias';

--- | Discador

If Object_id('Tempdb..#Discador') Is not null Drop table #Discador;
Create table #Discador (
	IdDiscador int,
	IdBase int,
	Data datetime,
	IdDevedor int,
	IdTitulo int,
	DDD char(2),
	Numero char(9),
	Origem varchar(20),
	Classificacao varchar(32),
	Referencia varchar(32),
	Campanha varchar(56),
	TipoTelefone varchar(32),
	DuracaoChamada float,
	DuracaoFalado float,
	DuracaoTabulando float,
	Atendimento int,
	CPC int,
	ValorRegularizacaoCPC money,
	Acordo int,
	ValorAcordo money,
	ValorRegularizacaoAcordo money
);

--- | Acordos

If Object_id('Tempdb..#Acordos') Is not null Drop table #Acordos;
Create table #Acordos (
	IdBase int,
	Referencia varchar(32),
	Valor money
);

--- | Base

If Object_id('Tempdb..#Base') Is not null Drop table #Base;
Create table #Base (
	IdBase int,
	Data datetime,
	IdDevedor int,
	IdTitulo int,
	CodigoReferencia smallint,
	Carteira varchar(64),
	Produto varchar(64),
	SubProduto varchar(64),
	Cluster varchar(4),
	FaixaAtraso varchar(32),
	ValorRegularizacao money,
	FaixaValor varchar(32)
);

--- | Extrato

If Object_id('Tempdb..#Extrato') Is not null Drop table #Extrato;
Create table #Extrato (
	Carteira varchar(64),
	CodigoReferencia smallint,
	IdDevedor int,
	Cluster varchar(4),
	SubProduto varchar(64),
	Prioridade varchar(120),
	DescricaoPrioridade varchar(120)
);

--- | Mailing

If Object_id('Tempdb..#Mailing') Is not null Drop table #Mailing;
Create table #Mailing (
	Data datetime,
	Hora time,
	CodigoReferencia smallint,
	Carteira varchar(64),
	Produto varchar(64),
	SubProduto varchar(64),
	Cluster varchar(4),
	FaixaAtraso varchar(32),
	FaixaValor varchar(32),
	Campanha varchar(56),
	Prioridade varchar(120),
	DescricaoPrioridade varchar(120),
	TipoTelefone varchar(32),
	Discagens int,
	Atendimento int,
	CPC int,
	ValorRegularizacaoCPC money,
	Acordo int,
	ValorAcordo money,
	ValorRegularizacaoAcordo money,
	Incomodo int,
	Maquina int,
	NaoAtende int,
	Ocupado int,
	TrunkLine int,
	NumeroInvalido int
);

------------------------------> Carga de tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Discador

Insert into #Discador (
					IdDiscador,
					IdBase,
					Data,
					IdDevedor,
					IdTitulo,
					DDD,
					Numero,
					Origem,
					Classificacao,
					Referencia,
					Campanha,
					TipoTelefone,
					DuracaoChamada,
					DuracaoFalado,
					DuracaoTabulando,
					Atendimento,
					CPC,
					Acordo
					)
Select
	a.IdDiscador,
	a.IdBase,
	a.Data,
	a.IdDevedor,
	a.IdTitulo,
	a.DDD,
	a.Numero,
	a.Origem,
	a.Classificacao,
	a.Referencia,
	a.Campanha,
	a.TipoTelefone,
	a.DuracaoChamada,
	a.DuracaoFalado,
	a.DuracaoTabulando,
	a.Atendimento,
	a.CPC,
	a.Acordo 
From dbDataDwItau.itau.Discador360 a With(nolock)
Where
	Exists (Select 1
			From dbDataDwItau.itau.Base360 b With(nolock)
			Where
				a.IdBase = b.IdBase
				and b.Data >= @DataRef);

--- | Acordos

Insert into #Acordos
Select
	IdBase,
	Referencia,
	Sum(Valor) as Valor
From dbDataDwItau.itau.Acordos360 With(nolock)
Where
	Data >= @DataRef
Group by
	IdBase,
	Referencia;

--- | Base

Insert into #Base
Select
	IdBase,
	Data,
	IdDevedor,
	IdTitulo,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	ValorRegularizacao,
	FaixaValor
From dbDataDwItau.itau.Base360 With(nolock)
Where
	Data >= @DataRef

--- | Extrato

Insert into #Extrato
Select
	Carteira,
	CodigoCarteira as CodigoReferencia,
	IdDevedor,
	Cluster,
	Produto,
	Prioridade,
	DescricaoPrioridade
From [srv-dbbi].dbDataDwItau.itau.ExtratoPurc With(nolock);

--- | Criação de indices

/* Discador */
Create Clustered Index IxDiscadorIdBase on #Discador (IdBase);
Create Nonclustered Index IxDiscadorOtimizacao on #Discador (IdBase, Campanha, Classificacao, TipoTelefone)  Include (IdDiscador, Atendimento, CPC, Acordo, Data);

/* Base */
Create Clustered Index IxBaseIdBase on #Base (IdBase);
Create Nonclustered Index IxBaseJoinExtrato on #Base (CodigoReferencia, IdDevedor, Cluster) Include (Data, Carteira, Produto, SubProduto);

/* Extrato */
Create Clustered Index IxExtratoChaves on #Extrato (CodigoReferencia, IdDevedor, Cluster);

--- | CTE de unificacao

With UnificacaoCTE as (

	Select
		a.IdDiscador,
		b.Data,
		TimeFromParts(Datepart(Hour, a.Data), 0, 0, 0, 0) as Hora,
		b.CodigoReferencia,
		b.Carteira,
		b.Produto,
		b.SubProduto,
		b.Cluster,
		b.FaixaAtraso,
		b.FaixaValor,
		a.Campanha,
		a.Classificacao,
		a.Referencia,
		a.TipoTelefone,
		a.DDD,
		a.Numero,
		a.DuracaoChamada,
		a.DuracaoFalado,
		a.DuracaoTabulando,
		a.Atendimento,
		a.CPC,
		Case when a.CPC > 0 then b.ValorRegularizacao end as ValorRegularizacaoCPC,
		a.Acordo,
		d.Valor as ValorAcordo,
		Case when a.Acordo > 0 then b.ValorRegularizacao end as ValorRegularizacaoAcordo,
		c.Prioridade,
		c.DescricaoPrioridade
	From #Discador a
	Inner join #Base b on a.IdBase = b.IdBase
	Left join #Extrato c on b.CodigoReferencia = c.CodigoReferencia
						   and b.IdDevedor = c.IdDevedor
						   and b.Cluster = c.Cluster
	Left join #Acordos d on a.IdBase = d.IdBase
							and a.Referencia = d.Referencia

)

Insert into #Mailing (
					Data,
					Hora,
					CodigoReferencia,
					Carteira,
					Produto,
					SubProduto,
					Cluster,
					FaixaAtraso,
					FaixaValor,
					Campanha,
					Prioridade,
					DescricaoPrioridade,
					TipoTelefone,
					Discagens,
					Atendimento,
					CPC,
					ValorRegularizacaoCPC,
					Acordo,
					ValorAcordo,
					ValorRegularizacaoAcordo,
					Incomodo,
					Maquina,
					NaoAtende,
					Ocupado,
					TrunkLine,
					NumeroInvalido
					)
Select
	Data,
	Hora,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	FaixaValor,
	Campanha,
	Prioridade,
	DescricaoPrioridade,
	TipoTelefone,
	Count(IdDiscador) as Discagens,
	Sum(Atendimento) as Atendimento,
	Sum(CPC) as CPC,
	Sum(ValorRegularizacaoCPC) as ValorRegularizacaoCPC,
	Sum(Acordo) as Acordo,
	Sum(ValorAcordo) as ValorAcordo,
	Sum(ValorRegularizacaoAcordo) as ValorRegularizacaoAcordo,
	Count(Case when Classificacao = 'Incomodo' then IdDiscador end) as Incomodo,
	Count(Case when Classificacao = 'Maquina' then IdDiscador end) as Maquina,
	Count(Case when Classificacao = 'Não Atende' then IdDiscador end) as NaoAtende,
	Count(Case when Classificacao = 'Ocupado' then IdDiscador end) as Ocupado,
	Count(Case when Classificacao = 'Trunk Line' then IdDiscador end) as TrunkLine,
	Count(Case when Classificacao = 'Numero Invalido' then IdDiscador end) as NumeroInvalido
From UnificacaoCTE
Group by
	Data,
	Hora,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	FaixaValor,
	Campanha,
	Prioridade,
	DescricaoPrioridade,
	TipoTelefone;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction

--- | Delete periodo de carregamento

Delete from itau.Mailing360 Where Data >= @DataRef;

--- | Insere dados em tabela fisíca

Insert into itau.Mailing360 (
							 Data,
							 Hora,
							 CodigoReferencia,
							 Carteira,
							 Produto,
							 SubProduto,
							 Cluster,
							 FaixaAtraso,
							 FaixaValor,
							 Campanha,
							 Prioridade,
							 DescricaoPrioridade,
							 TipoTelefone,
							 Discagens,
							 Atendimento,
							 CPC,
							 ValorRegularizacaoCPC,
							 Acordo,
							 ValorAcordo,
							 ValorRegularizacaoAcordo,
							 Incomodo,
							 Maquina,
							 NaoAtende,
							 Ocupado,
							 TrunkLine,
							 NumeroInvalido
						    )
Select
	Data,
	Hora,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	FaixaValor,
	Campanha,
	Prioridade,
	DescricaoPrioridade,
	TipoTelefone,
	Discagens,
	Atendimento,
	CPC,
	ValorRegularizacaoCPC,
	Acordo,
	ValorAcordo,
	ValorRegularizacaoAcordo,
	Incomodo,
	Maquina,
	NaoAtende,
	Ocupado,
	TrunkLine,
	NumeroInvalido
From #Mailing;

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
    @NomeTabelaOrigem = 'misitau.dbo.Mailing',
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