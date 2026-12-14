USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcFunilDia360]    Script Date: 14/12/2026 14:50:35 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER procedure [itau].[ProcFunilDia360] 
	@DataIni date = null,   /* padrão: hoje - etl.Parametros 'DiasReprocessoResumos' */
	@DataFim date = null    /* padrão: hoje */
as

------------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
	Nome: ProcFunilDia360
	Origem: itau.ContratoDia360
	Destino: itau.FunilDia360
	Estratégia: Janela. Substitui (Delete + Insert na mesma transação) os dias de @DataIni a @DataFim.
				Retenção: etl.TabelasExpurgo (4 meses).
	Regras: nenhuma regra própria, só soma a analítica (as regras do funil ficam na itau.ProcContratoDia360).
			Base = contratos; Indicador = contratos com o evento (unique); IndicadorTotal = quantidade de registros (total),
			só em Atendimento e CPC (nos demais há no máximo 1 acordo válido por contrato/dia: total = unique).
    DataCriação: 21/08/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização: 07/10/2026
    Atualizado por: João Henrique Cavalheiro Grillo

    Descrição atualização: (Data, Atualizado por, Descrição, git)
	
	07/10/2026 João Henrique Cavalheiro Grillo:
		- Campos / Métricas: Incluído valor de acordo, vencimento e pagamento da 1ª parcela para suporte às análises de WO (valor de regularização) e Ativo (1ª Parcela e Regularização).
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.FunilDia360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DiasReprocesso int,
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

Set @DataFim = Isnull(@DataFim, Convert(date, Getdate()));
Set @DataIni = Isnull(@DataIni, Dateadd(day, -Isnull(@DiasReprocesso, 3), @DataFim));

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

/* O funil nasce da analítica: sem o último dia dela não há o que resumir */
If not exists (Select 1 From itau.DevedoresDia360 Where Data = @DataFim)
    Throw 50007, 'itau.DevedoresDia360 sem dados do dia: execute itau.ProcDevedoresDia360 antes.', 1;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Substitui os dias da janela

Delete a
From itau.FunilDia360 a
Where
    a.Data >= @DataIni
    and a.Data <= @DataFim;

--- | Soma a analítica por segmento

Insert into dbDataDwItau.itau.FunilDia360 (
										Data,
										CodigoReferencia,
										Carteira,
										Produto,
										SubProduto,
										Cluster,
										Mailing,
										FaixaAtraso,
										FaixaValor,
										Base,
										ValorRegularizacao,
										ValorSaldoVencido,
										DiscagensDiscador,
										DiscagensDigital,
										Trabalhado,
										Atendido,
										CPC,
										Acordo,
										ValorAcordo,
										ValorAcordoRegularizacao,
										Vencimento,
										ValorVencimento,
										ValorVencimentoRegularizacao,
										Pagamento,
										ValorPagamento,
										ValorPagamentoRegularizacao
										)
Select
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	Mailing,
	FaixaAtraso,
	FaixaValor,
	Count(IdDevedor) as Base,
	Sum(ValorRegularizacao) as ValorRegularizacao,
	Sum(SaldoVencido) as ValorSaldoVencido,
	Sum(DiscagensDiscador) as DiscagensDiscador,
	Sum(DiscagensDiscadorDigital) as DiscagensDigital,
	Sum(Trabalhado) as Trabalhado,
	Sum(Atendimento) as Atendido,
	Sum(CPC) as CPC,
	Sum(Acordo) as Acordo,
	Sum(ValorAcordo) as ValorAcordo,
	Sum(ValorAcordoRegularizacao) as ValorAcordoRegularizacao,
	Sum(Vencimento) as Vencimento,
	Sum(ValorVencimento) as ValorVencimento,
	Sum(ValorVencimentoRegularizacao) as ValorVencimentoRegularizacao,
	Sum(Pagamento) as Pagamento,
	Sum(ValorPagamento) as ValorPagamento,
	Sum(ValorPagamentoRegularizacao) as ValorPagamentoRegularizacao
From dbDataDwItau.itau.DevedoresDia360 With(nolock)
Where 
	Data >= @DataIni
	and Data <= @DataFim
Group by
	Data,
	CodigoReferencia,
	Carteira,
	Produto,
	SubProduto,
	Cluster,
	Mailing,
	FaixaAtraso,
	FaixaValor;

Set @LinhasInseridas = @@RowCount;

Select
    @LinhasOrigem = Count(*)
From itau.DevedoresDia360
Where
    Data >= @DataIni
    and Data <= @DataFim;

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
    @NomeTabelaOrigem = 'itau.DevedoresDia360',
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