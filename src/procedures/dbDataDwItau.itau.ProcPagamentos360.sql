USE [dbDataDwItau]
GO
/****** Object:  StoredProcedure [itau].[ProcPagamentos360]    Script Date: 14/12/2026 14:51:26 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER   Procedure [itau].[ProcPagamentos360] 
	@DataReprocessamento date = null  /* opcional: reprocessa uma data específica */
as 

------------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
	Nome: ProcPagamentos360
	Origem: misiatu.misitau.dbo.Acordos, TiposAcordos, StatusAcordos, OrigensAcordos, AcordosParcelasNegociadas, AcordosParcelasPagar, Usuarios
	Destino: misitau.Pagamentos360
	Estratégia: Janela móvel (etl.Parametros DiasReprocessoPagamentos, padrão 3, máximo 7): relê os pagamentos da janela
				e insere os que ainda não existem, na foto do dia do pagamento.
	DataCriação: 12/08/2026
	Criado por: Leonardo Matheus Talarico
	DataAtualização: 17/08/2026
	Atualizado por: João Henrique Cavalheiro Grillo

	Descrição atualização: (Data, Atualizado por, Descrição, git)
	17/08/2026 João Henrique Cavalheiro Grillo: Refatoramento da procedure com busca de melhoria no tempo de execução e elegebilidade do código.

	31/08/2026 Leonardo Matheus Talarico: Foi feito uma alteração na procedure, onde será considerado como Origem as linhas que não estão presentes na tabela
	de Pagamentos360, para evitar divergencia entre as linhas de origem com as de destino

*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'itau.Pagamentos360',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @DataRef date = Coalesce(@DataReprocessamento, Convert(date, Getdate())),
        @DiasReprocesso int,
        @DataIni date,
        @LinhasOrigem int = 0,
        @LinhasInseridas int = 0,
        @LinhasAtualizadas int = 0,
        @LinhasDescartadas int = 0,
        @MensagemErro varchar(max),
        @NumeroErro int,
        @LinhaErro int;

/* Janela de reprocesso dos pagamentos (padrão 3, máximo 7) */
Select
    @DiasReprocesso = Try_convert(int, Valor)
From etl.Parametros
Where
    NomeParametro = 'DiasReprocessoPagamentos';

Set @DiasReprocesso = Case when Isnull(@DiasReprocesso, 3) > 7 then 7 else Isnull(@DiasReprocesso, 3) end;
Set @DataIni = Dateadd(day, -@DiasReprocesso, @DataRef);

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

--------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop Table if exists #Pagamentos;
Create table #Pagamentos (
	IdBase int,
	Data datetime,
	IdAcordo int,
	TipoAcordo varchar(32),
	IdDevedor int,
	IdTitulo int,
	Plano int,
	NumeroParcela int,
	DataPagamento datetime,
	ValorPago money,
	Referencia varchar(64),
	Proposta char(1),
	DataAprovacaoProposta datetime,
	StatusAcordo varchar(64),
	IdOrigemAcordo char(2)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

--- | Pagamentos

Insert into #Pagamentos (
						 IdAcordo,
						 TipoAcordo,
						 IdDevedor,
						 IdTitulo,
						 Plano,
						 NumeroParcela,
						 DataPagamento,
						 ValorPago,
						 Referencia,
						 Proposta,
						 DataAprovacaoProposta,
						 StatusAcordo,
						 IdOrigemAcordo
						)
Select distinct
	a.IdAcordo,
	b.TipoAcordo,
	a.IdDevedor,
	c.IdTitulo,
	a.Plano,
	d.NumeroParcela,
	d.DataPagamento,
	d.ValorPago,
	e.Referencia,
	a.Proposta,
	a.DataAprovacaoProposta,
	f.StatusAcordo,
	g.IdOrigemAcordo
From misitau.misitau.dbo.Acordos a With(nolock)
Inner join misitau.misitau.dbo.TiposAcordos b With(nolock) on a.IdTipoAcordo = b.IdTipoAcordo
Inner join misitau.misitau.dbo.AcordosParcelasNegociadas c With(nolock) on a.IdAcordo = c.IdAcordo
Inner join misitau.misitau.dbo.AcordosParcelasPagar d With(nolock) on a.IdAcordo = d.IdAcordo
Inner join misitau.misitau.dbo.Usuarios e With(nolock) on a.IdNegociadorResponsavel = e.IdUsuario
Inner join misitau.misitau.dbo.StatusAcordos f With(nolock) on a.IdStatusAcordo = f.IdStatusAcordo
Left join (Select 
			o.IdAcordo,
			Max(o.IdOrigemAcordo) as IdOrigemAcordo
		   From
			misitau.misitau.dbo.OrigemAcordos o
		   Group by
			o.IdAcordo) g on a.IdAcordo = g.IdAcordo
Where
	d.DataPagamento >= @DataIni
	and d.DataPagamento < Dateadd(day, 1, @DataRef);

Set @LinhasOrigem = @@RowCount;

Create clustered index IxPagamentos on #Pagamentos (IdAcordo, NumeroParcela, IdTitulo);

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

/* Pagamentos sem título/devedor na foto do dia do pagamento (não geram IdBase) */
Select
    @LinhasDescartadas = Count(*)
From #Pagamentos a
Where
    Not exists (Select 1
                From itau.Base360 b
                Where 
                    b.Data = a.DataPagamento
                    and b.IdDevedor = a.IdDevedor
                    and b.IdTitulo = a.IdTitulo);

Begin Transaction;

Insert into dbDataDwItau.itau.Pagamentos360 (
											 IdBase,
											 Data,
											 IdAcordo,
											 TipoAcordo,
											 IdDevedor,
											 IdTitulo,
											 Plano,
											 NumeroParcela,
											 ValorPago,
											 Referencia,
											 Proposta,
											 DataAprovacaoProposta,
											 StatusAcordo,
											 IdOrigemAcordo
											)
Select
	b.IdBase,
	b.Data,
	a.IdAcordo,
	a.TipoAcordo,
	b.IdDevedor,
	b.IdTitulo,
	b.Plano,
	b.NumeroParcela,
	a.ValorPago,
	a.Referencia,
	a.Proposta,
	a.DataAprovacaoProposta,
	a.StatusAcordo,
	a.IdOrigemAcordo
From #Pagamentos a
inner join itau.Base360 b on b.Data = a.DataPagamento
							 and b.IdDevedor = a.IdDevedor
							 and b.IdTitulo = a.IdTitulo
Where
	not exists (Select 1
				From dbDataDwItau.itau.Pagamentos360 b With(nolock)
				Where 
					a.IdBase = b.IdBase
					and a.IdAcordo = b.IdAcordo
					and a.NumeroParcela = b.NumeroParcela);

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
    @NomeTabelaOrigem = 'misitau.dbo.Acordos',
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