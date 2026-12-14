USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcResumoOperacional360]    Script Date: 14/12/2026 14:59:03 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER Procedure [itau].[ProcResumoOperacional360] 
	@DataIni date = null,   /* padrão: hoje - etl.Parametros 'DiasReprocessoResumos' */
	@DataFim date = null    /* padrão: hoje */
as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
	Nome: ProcResumoOperacional360
	Origem: itau.CRM360, itau.Acordos360, itau.Base360, misitau.misitau.dbo.Usuarios
	Destino: itau.ResumoOperacional360
	Estratégia: Janela. Substitui (Delete + Insert na mesma transação) os dias de @DataIni a @DataFim.
				Retenção: etl.TabelasExpurgo (4 meses).
	Regras: Produção por operador (Referencia) e hora, sem o usuário de sistema (etl.Parametros 'ReferenciaSistema').
			Registros de CRM com Acordo = 1 e CPC = 0 são ignorados (informativo de sistema do acordo, ex.: ocorrência 550);
			vale a tabulação do operador, que vem com CPC = 1.
			Atendimento e CPC = registros de CRM com a flag (não contratos).
			Acordo = registro de CRM com acordo, não cancelado no mesmo dia nem antes (Acordos360), contado 1 vez por acordo
			(no primeiro registro do acordo na janela); registro sem IdAcordo conta 1 por registro.
			ValorAcordo = valor da 1ª parcela do acordo.
			ValorSaldoVencido soma o SaldoVencido da Base360 por registro de CRM (2 contatos no mesmo contrato na mesma hora somam 2x).
			CPCNaoAcordo = registros de CRM com CPC = 1 e sem tabulação de acordo (CRM360.Acordo = 0). Acordo tabulado, mesmo
			cancelado ou repetido, não entra aqui. Acordo (coluna) continua sendo acordos distintos e válidos, então
			CPC - CPCNaoAcordo (registros de CPC com acordo tabulado) pode ser maior que Acordo.
    DataCriação: 01/10/2026
    Criado por: Leonardo Matheus Talarico
    DataAtualização: 09/10/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	09/10/2026 João Henrique Cavalheiro Grillo:
		- Incluido o valor de regularizacao do acordo
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.ResumoOperacional360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DiasReprocesso int,
        @ReferenciaSistema varchar(64),
        @DataFimExclusiva date,
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

/* Janela: [@DataIni, @DataFim]. Padrão: últimos N dias (etl.Parametros 'DiasReprocessoResumos') até hoje */
Select
    @DiasReprocesso = Try_convert(int, Valor)
From etl.Parametros
Where
    NomeParametro = 'DiasReprocessoResumos';

Select
    @ReferenciaSistema = Valor
From etl.Parametros
Where
    NomeParametro = 'ReferenciaSistema';

Set @DataFim = Isnull(@DataFim, Convert(date, Getdate()));
Set @DataIni = Isnull(@DataIni, Dateadd(day, -Isnull(@DiasReprocesso, 3), @DataFim));
Set @DataFimExclusiva = Dateadd(day, 1, @DataFim);
Set @ReferenciaSistema = Isnull(@ReferenciaSistema, '000000');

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

If @DataIni > @DataFim
    Throw 50030, 'Janela inválida: @DataIni maior que @DataFim.', 1;

If not exists (Select 1 From itau.Base360 Where Data = @DataFim)
    Throw 50006, 'itau.Base360 sem foto do dia: execute itau.ProcBase360 antes.', 1;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

If Object_id('Tempdb..#ResumoOperacional') Is not null Drop table #ResumoOperacional;
Create table #ResumoOperacional (
	Data date,
	Hora time,
	CodigoReferencia smallint,
	Carteira varchar(64),
	Produto	varchar(64),
	SubProduto varchar(64),
	Cluster varchar(4),
	FaixaAtraso	varchar(32),
	ValorRegularizacao money,
	FaixaValor varchar(32),
	Referencia varchar(64),
	Nome varchar(128),
	Atendimento int,
	CPC int,
	Acordo int,
	ValorAcordo money,
	ValorAcordoRegularizacao money
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Registros de CRM

With AcordosCTE as (

	Select distinct
		IdBase,
		IdAcordo,
		DataCancelamento,
		Valor
	From dbDataDwItau.itau.Acordos360 With(nolock)
),

CRMCTE as (

	Select
		a.IdBase,
		Data,
		Cast(Dateadd(hour, Datediff(hour, 0, Data), 0) as time) as Hora,
		TipoOcorrencia,
		a.Referencia,
		c.Nome,
		Atendimento,
		CPC,
		Case when Convert(date,b.DataCancelamento) = Convert(date,a.Data) then null else Acordo end as Acordo,
		Case when Convert(date,b.DataCancelamento) = Convert(date,a.Data) then null else Valor end as ValorAcordo
	From dbDataDwItau.itau.CRM360 a With(nolock)
	Left join AcordosCTE b With(nolock) on a.IdBase = b.IdBase
										   and a.IdAcordo = b.IdAcordo
	Left join misitau.misitau.dbo.Usuarios c With(nolock) on a.Referencia = c.Referencia
	Where
		a.Referencia <> @ReferenciaSistema

),
ResumoOperacional as (
	Select
		Convert(date,a.Data) as Data,
		a.Hora,
		b.CodigoReferencia,
		b.Carteira,
		b.Produto,
		b.SubProduto,
		b.Cluster,
		Max(b.FaixaAtraso) as FaixaAtraso,
		Sum(b.ValorRegularizacao) as ValorRegularizacao,
		Max(b.FaixaValor) as FaixaValor,
		a.Referencia,
		a.Nome,
		Sum(a.Atendimento) as Atendimento,
		Sum(a.CPC) as CPC,
		Sum(a.Acordo) as Acordo,
		Sum(Case when a.Acordo > 0 then a.ValorAcordo end) as ValorAcordo,
		Sum(Case when a.Acordo > 0 then b.ValorRegularizacao end) as ValorAcordoRegularizacao
	From CRMCTE a
	Inner join dbDataDwItau.itau.Base360 b With(nolock) on a.IdBase = b.IdBase
	Group by
		Convert(date,a.Data),
		a.Hora,
		b.CodigoReferencia,
		b.Carteira,
		b.Produto,
		b.SubProduto,
		b.Cluster,
		a.Referencia,
		a.Nome
)
Insert into #ResumoOperacional (
								Data,
								Hora,
								CodigoReferencia,
								Carteira,
								Produto,
								SubProduto,
								Cluster,
								FaixaAtraso,
								ValorRegularizacao,
								FaixaValor,
								Referencia,
								Nome,
								Atendimento,
								CPC,
								Acordo,
								ValorAcordo,
								ValorAcordoRegularizacao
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
	ValorRegularizacao,
	FaixaValor,
	Referencia,
	Nome,
	Atendimento,
	CPC,
	Acordo,
	ValorAcordo,
	ValorAcordoRegularizacao
From ResumoOperacional
Order by 
	1;

Set @LinhasOrigem = @@RowCount;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Delete na tabela fisica

Delete dbDataDwItau.itau.ResumoOperacional360;

--- | Tabela fisica

Insert into dbDataDwItau.itau.ResumoOperacional360(
												   Data,
												   Hora,
												   CodigoReferencia,
												   Carteira,
												   Produto,
												   SubProduto,
												   Cluster,
												   FaixaAtraso,
												   ValorRegularizacao,
												   FaixaValor,
												   Referencia,
												   Nome,
												   Atendimento,
												   CPC,
												   Acordo,
												   ValorAcordo,
												   ValorAcordoRegularizacao
												  )
Select distinct
    Data,
	Hora,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	FaixaAtraso,
	ValorRegularizacao,
	FaixaValor,
	Referencia,
	Nome,
	Atendimento,
	CPC,
	Acordo,
	ValorAcordo,
	ValorAcordoRegularizacao
From #ResumoOperacional a With(nolock);

Set @LinhasInseridas = @@RowCount;

--- | Atualiza o controle de carga na mesma transação (dado e controle andam juntos)

Update etl.ControleCarga
Set UltimaDataAtualizacao = Case
                                when @DataFim > Isnull(Convert(date, UltimaDataAtualizacao), '19000101')
                                then Convert(datetime2(3), @DataFim)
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
    @NomeTabelaOrigem = 'pan.CRM360',
    @NomeTabelaDestino = @NomeTabela,
    @LinhasOrigem = @LinhasOrigem,
    @LinhasInseridas = @LinhasInseridas,
    @LinhasAtualizadas = @LinhasAtualizadas;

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