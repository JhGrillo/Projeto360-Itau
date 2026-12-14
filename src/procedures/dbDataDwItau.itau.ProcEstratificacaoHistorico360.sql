USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcEstratificacaoHistorico360]    Script Date: 14/12/2026 14:50:18 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   procedure [itau].[ProcEstratificacaoHistorico360] 
	@DataReprocessamento date = null  /* opcional: reprocessa uma data específica */
as

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcEstratificacaoHistorico360
    DataCriação: 20/10/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 
    Atualizado por: 

    Descrição atualização: 

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.EstratificacaoHistorico360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DataRef date = Coalesce(@DataReprocessamento, Convert(date, Getdate())),
		@DataIni date,
		@DataFim date,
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

Set @DataIni = Dateadd(mm,Datediff(mm,0,@DataRef),0);
Set @DataFim = Convert(date,Getdate());

------------------------------> Criação de tabelas

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Resumo

If Object_id('Tempdb..#Resumo') Is not null Drop table #Resumo;
Create table #Resumo (
	Data datetime,
	CodigoReferencia smallint,
	Carteira varchar(64),
	Produto varchar(64),
	SubProduto varchar(64),
	Cluster varchar(4),
	FaixaAtraso varchar(32),
	FaixaValor varchar(32),
	Base int,
	SaldoVencido money,
	ValorRegularizacao money
);

------------------------------> Insere dados em tabelas

Set @Etapa = 'Carga das Tabelas';

--- | Resumo

/* Captura a foto do mês por cada cluster disponivel no contrato */
With Foto as (
	Select
		Min(IdBase) as IdBase,
		IdDevedor,
		IdTitulo
	From dbDataDwItau.itau.Base360 With(nolock)
	Where
		Data between @DataIni and @DataFim
	Group by
		IdDevedor,
		IdTitulo,
		Cluster
),

BaseCTE as (
	Select
		Data,
		IdBase,
		IdDevedor,
		IdTitulo,
		CodigoReferencia,
		Carteira,
		Produto,
		SubProduto,
		Cluster,
		FaixaAtraso,
		SaldoVencido,
		ValorRegularizacao,
		FaixaValor
	From dbDataDwItau.itau.Base360 a With(nolock)
	Where
		Exists (Select 1
				From Foto b
				Where
					a.IdBase = b.IdBase)
),

/* Unifica a visão por devedor */
DevedoresUnificados as (

	Select
		Data,
		IdDevedor,
		CodigoReferencia,
		Carteira,
		Produto,
		SubProduto,
		Cluster,
		Max(FaixaAtraso) as FaixaAtraso,
		Max(FaixaValor) as FaixaValor,
		Sum(SaldoVencido) as SaldoVencido,
		Sum(ValorRegularizacao) as ValorRegularizacao
	From BaseCTE
	Group by
		Data,
		IdDevedor,
		CodigoReferencia,
		Carteira,
		Produto,
		SubProduto,
		Cluster

)

/* Gera o resumo por devedor */
Insert into #Resumo (
					Data,
					CodigoReferencia,
					Carteira,
					Produto,
					SubProduto,
					Cluster,
					FaixaAtraso,
					FaixaValor,
					Base,
					SaldoVencido,
					ValorRegularizacao
					)
Select 
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	FaixaValor,
	Count(distinct IdDevedor) as Base,
	Sum(SaldoVencido) as SaldoVencido,
	Sum(ValorRegularizacao) as ValorRegularizacao
From DevedoresUnificados
Group by
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	FaixaValor;

Set @LinhasOrigem = @@Rowcount;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia Final';

Begin Transaction;

--- | Limpa histório de processamento

Delete from dbDataDwItau.itau.EstratificacaoHistorico360 Where Data between @DataIni and @DataFim;

--- | Insert final

Insert into dbDataDwItau.itau.EstratificacaoHistorico360 (
														Data,
														CodigoReferencia,
														Carteira,
														Produto,
														SubProduto,
														Cluster,
														FaixaAtraso,
														FaixaValor,
														Base,
														SaldoVencido,
														ValorRegularizacao
														)
Select
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	FaixaValor,
	Base,
	SaldoVencido,
	ValorRegularizacao
From #Resumo;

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