USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcAnaliticoFunilDia360]    Script Date: 14/12/2026 14:48:04 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [itau].[ProcAnaliticoFunilDia360] 
	@DataIni date = null,   /* padrão: hoje */
	@DataFim date = null    /* padrão: hoje */
as 

------------------------------> Descrição da procedure

/*

     Padrão de escrita: PascalCase
	Nome: ProcFunilUnique360
	Origem: itau.Discador360, itau.DiscadorDigital360, itau.CRM360, itau.Acordos360, itau.Vencimentos360, itau.Acordos360,ìtau.Pagamentos360, itau.BaseMailing360
	Destino: itau.AnaliticoFunilDia360
	Estratégia: Racalcula a ultima DataAtualizacao dentro do Controle de cargas.
	Regras: Contrato = IdDevedor + IdTitulo. Em cada dia, quantos contratos já tiveram a etapa desde o dia 1 do mês.
			Mailing: contrato conta desde o primeiro dia em que esteve no mailing ou foi trabalhado.
			Faixas do contrato no mês = maior faixa do mês, na ordem das tabelas de faixas (faixa fora delas fica por último).
			SaldoVencido = maior SaldoVencido do contrato no mês, a partir da entrada (e do dia de cada evento).  [VALIDAR]
			Valores de acordo/vencimento/pagamento = acumulado dos valores diários.
    DataCriação: 21/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 07/10/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	07/10/2026 João Henrique Cavalheiro Grillo: Foi adicionado a validação de horário de execução onde até as 12h será executado 1 dia anterior, após é realizado o processamento
	do dia atual apenas. Também foi incluído o valor de saldo vencido, valor de acordo, vencimento e pagamento da primeira parcela apenas, por regra de negócio da carteira, pois o WO avaliam o valor
	de regualizacao, e ativo avaliam o valor da primeira parcela do acordo e valor regularização.
	E também foi feito uma mudança no código, onde toda lógica foi aplicado no Cross Apply com intuito de melhorar a legibilidade do código.

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.AnaliticoFunilDia360',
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

/* O analítico nasce da foto da Base360: sem a foto do último dia não há o que resumir */
If not exists (Select 1 From itau.Base360 Where Data = @DataFim)
    Throw 50006, 'itau.Base360 sem foto do dia: execute itau.ProcBase360 antes.', 1;

--------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

If Object_id('Tempdb..#Analitico') Is not null Drop table #Analitico;
Create table #Analitico (
	Data datetime,
	IdDevedor int,
	CodigoReferencia smallint,
	Carteira varchar(64),
	Produto varchar(64),
	SubProduto varchar(64),
	Cluster varchar(4),
	FaixaAtraso varchar(32),
	ValorRegularizacao money,
	ValorSaldoVencido money,
	FaixaValor varchar(32),
	Mailing int,
	DiscagensDiscador int,
	DiscagensDigital int,
	Trabalhado int,
	Atendido int,
	CPC int,
	Acordo int,
	ValorAcordo money,
	ValorAcordoRegularizacao money,
	Vencimento int,
	ValorVencimento money,
	ValorVencimentoRegularizacao money,
	Pagamento int,
	ValorPagamento money,
	ValorPagamentoRegularizacao money
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Analitico

/* Agregação de discador */
With DiscadorCTE as (
	Select
		IdBase,
		Count(IdDiscador) as DiscagensDiscador
	From dbDataDwItau.itau.Discador360 With(nolock)
	Where
		Data between @DataIni and @DataFim
	Group by
		IdBase
),

/* Agregação do CRM */
DiscadorDigitalCTE as (
	Select
		IdBase,
		Count(IdDiscadorDigital) as DiscagensDigital
	From dbDataDwItau.itau.DiscadorDigital360 With(nolock)
	Where
		Data between @DataIni and @DataFim
	Group by
		IdBase
),

/* Agregação do CRM */
CRMCTE as (
	Select
		IdBase,
		Max(Atendimento) as Atendimento,
		Max(CPC) as CPC,
		Max(Acordo) as Acordo
	From dbDataDwItau.itau.CRM360 With(nolock)
	Where
		Data between @DataIni and @DataFim
	Group by
		IdBase
),

/* Agregação dos acordos */
AcordosCTE as (
	Select distinct
		IdBase,
		Sum(Valor) as ValorAcordo
	From dbDataDwItau.itau.Acordos360 With(nolock)
	Where
		Data between @DataIni and @DataFim
		and NumeroParcela = 1
		and (DataCancelamento is null or Convert(date,DataCancelamento) > Data)
	Group by
		IdBase
),

/* Agregação dos vencimentos */
VencimentosCTE as (
	Select distinct
		IdBase,
		Sum(Valor) as ValorAcordo
	From dbDataDwItau.itau.Vencimentos360 a With(nolock)
	Where
		Data between @DataIni and @DataFim
		and NumeroParcela = 1
		and (DataCancelamento is null
		or Convert(date,DataCancelamento) > Data)
		and Not Exists (Select 1
					    From dbDataDwItau.itau.Pagamentos360 b
						Where
							a.IdAcordo = b.IdAcordo
							and a.NumeroParcela = b.NumeroParcela)
	Group by
		IdBase
),

/* Agregação dos pagamentos */
PagamentosCTE as (
	Select distinct
		IdBase,
		Sum(ValorPago) as ValorPago
	From dbDataDwItau.itau.Pagamentos360 With(nolock)
	Where
		Data between @DataIni and @DataFim
		and NumeroParcela = 1
	Group by
		IdBase
),

/* Agregação do mailing */
MailingCTE as (
	Select distinct
		IdBase,
		IdRetirada
	From dbDataDwItau.itau.BaseMailing360 With(nolock)
	Where
		Data between @DataIni and @DataFim
)

Insert into #Analitico
Select distinct
	Base.Data, 
	Base.IdDevedor,
	Base.CodigoReferencia,
	Base.Carteira, 
	Base.Produto, 
	Base.SubProduto, 
	Base.Cluster,  
	Base.FaixaAtraso, 
	Base.ValorRegularizacao, 
	Base.SaldoVencido,
	Base.FaixaValor, 
	Calculos.Mailing,
	Discador.DiscagensDiscador,
	DiscadorDigital.DiscagensDigital,
	Calculos.Trabalhado,
	Calculos.Atendido,
	Calculos.CPC,
	Calculos.Acordo,
	Calculos.ValorAcordo,
	Calculos.ValorAcordoRegularizacao,
	Calculos.Vencimento,
	Calculos.ValorVencimento,
	Calculos.ValorVencimentoRegularizacao,
	Calculos.Pagamento,
	Calculos.ValorPagamento,
	Calculos.VaorPagamentoRegularizacao
From dbDataDwItau.itau.Base360 Base With(nolock)
Left join DiscadorCTE Discador on Base.IdBase = Discador.IdBase
Left join DiscadorDigitalCTE DiscadorDigital on Base.IdBase = DiscadorDigital.IdBase
Left join CRMCTE CRM on Base.IdBase = CRM.IdBase
Left join AcordosCTE Acordos on Base.IdBase = Acordos.IdBase
Left join VencimentosCTE Vencimentos on Base.IdBase = Vencimentos.IdBase
Left join PagamentosCTE Pagamentos on Base.IdBase = Pagamentos.IdBase
Left join MailingCTE Mailing on Base.IdBase = Mailing.IdBase
Cross Apply(Select
				Case
					when Mailing.IdBase is null then 0
					when Mailing.IdRetirada > 0 and Discador.IdBase is null then 0
					else 1
				end as Mailing,
				Case when Discador.DiscagensDiscador > 0 or DiscadorDigital.DiscagensDigital > 0 or CRM.IdBase is not null or Acordos.IdBase is not null then 1 end as Trabalhado,
				Case when Acordos.IdBase is not null then 1 else CRM.Atendimento end as Atendido,
				Case when Acordos.IdBase is not null then 1 else CRM.CPC end as CPC,
				Case when Acordos.IdBase is not null then 1 else CRM.Acordo end as Acordo,
				Case when Acordos.IdBase is not null then Acordos.ValorAcordo end as ValorAcordo,
				Case when Acordos.IdBase is not null then Base.ValorRegularizacao end as ValorAcordoRegularizacao,
				Case when Vencimentos.IdBase is not null or Pagamentos.IdBase is not null then 1 end as Vencimento,
				Case when Vencimentos.IdBase is not null or Pagamentos.IdBase is not null then isnull(Vencimentos.ValorAcordo, Pagamentos.ValorPago) end as ValorVencimento,
				Case when Vencimentos.IdBase is not null or Pagamentos.IdBase is not null then Base.ValorRegularizacao end as ValorVencimentoRegularizacao,
				Case when Pagamentos.IdBase is not null then 1 end as Pagamento,
				Case when Pagamentos.IdBase is not null then Pagamentos.ValorPago end  as ValorPagamento,
				Case when Pagamentos.IdBase is not null then Base.ValorRegularizacao end VaorPagamentoRegularizacao) as Calculos

Where
	Base.Data between @DataIni and @DataFim
	and Base.CodigoReferencia = 777;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction

If Object_id('dbDataDwItau.itau.AnaliticoFunilDia360') is not null Drop table dbDataDwItau.itau.AnaliticoFunilDia360;
Select
	Data,
	IdDevedor,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	Mailing,
	Max(FaixaAtraso) as FaixaAtraso,
	Sum(ValorRegularizacao) as ValorRegularizacao,
	Sum(ValorSaldoVencido) as ValorSaldoVencido,
	Max(FaixaValor) as FaixaValor,
	Sum(Distinct DiscagensDiscador) as DiscagensDiscador,
	Sum(Distinct DiscagensDigital) as DiscagensDigital,
	Max(Trabalhado) as Trabalhado,
	Max(Atendido) as Atendido,
	Max(CPC) as CPC,
	Max(Acordo) as Acordo,
	Sum(ValorAcordo) as ValorAcordo, 
	Sum(ValorAcordoRegularizacao) as ValorAcordoRegularizacao,
	Max(Vencimento) as Vencimento,
	Sum(ValorVencimento) as ValorVencimento,
	Sum(ValorVencimentoRegularizacao) as ValorVencimentoRegularizacao,
	Max(Pagamento) as Pagamento,
	Sum(ValorPagamento) as ValorPagamento,
	Sum(ValorPagamentoRegularizacao) as ValorPagamentoRegularizacao
into dbDataDwItau.itau.AnaliticoFunilDia360
From #Analitico
Group by
	Data,
	IdDevedor,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	Mailing;

Set @LinhasInseridas = @@Rowcount;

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
    @NomeTabelaOrigem = 'itau.Base360 + fatos',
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