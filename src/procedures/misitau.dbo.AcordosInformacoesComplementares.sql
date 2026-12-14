/****** Object:  StoredProcedure [dbo].[ProcAcordosInformacoesComplementares]    Script Date: 14/12/2026 11:56:46 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER procedure [dbo].[ProcAcordosInformacoesComplementares] 
	@DataReprocessamento datetime2(3) = null  /* opcional: força releitura a partir desta data */
as

------------------------------> Descrição da procedure

/*
	Padrão de escrita: PascalCase
    Nome: ProcAcordosInformacoesComplementares
    Origem: cli.AcordosInformacoesComplementares
    Destino: dbo.AcordosInformacoesComplementares
    Estratégia: Incremental: novos por chave (> UltimoId) + alterados por DataAtualizacao (>= watermark - margem), upsert
	DataCriação: 27/07/2026
	Criado por: João Henrique Cavalheiro Grillo
	DataAtualização: 30/07/2026
	Atualizado por: João Henrique Cavalheiro Grillo

	Descrição atualização: (Data, Atualizado por, Descrição, git)

	30/07/2026 João Henrique Cavalheiro Grillo: Foi alterado a forma que captura dados, agora se baseia nas datas da penultima execução da dbo.Acordo para seguir a mesma regra
	consultando diretamente na origem, agora a procedure é mais escalave.
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.AcordosInformacoesComplementares',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Agora datetime2(3) = log.FnDataHoraAtual(),
		@DataPagamento datetime,
        @UltimoId bigint,
        @NovoUltimoId bigint,
        @IdOrfaoMin bigint,
        @UltimaData datetime2(3),
        @NovaUltimaData datetime2(3),
        @DataInicioCarga date,
        @DiasReprocessamento smallint,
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

------------------------------> Leitura do controle de carga

Set @Etapa = 'Leitura do controle de carga';

Select
    @UltimoId = Isnull(UltimoId, 0),
    @UltimaData = Coalesce(@DataReprocessamento, Dateadd(minute, -MargemMinutos, UltimaDataAtualizacao), DataInicioCarga),
    @DataInicioCarga = DataInicioCarga,
    @DiasReprocessamento = DiasReprocessamento
From etl.ControleCarga
Where
    NomeTabela = @NomeTabela;

If @@Rowcount = 0
    Throw 50001, 'Tabela não cadastrada em etl.ControleCarga.', 1;

/* Destino vazio (primeira carga, truncate manual ou expurgo) => recomeça do zero */
If Not exists (Select 1 From dbo.AcordosInformacoesComplementares)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

Set @DataPagamento = Case
						when Datepart(dw,@UltimaData) = 2 then Convert(date,Dateadd(day,-3,@UltimaData))
						else Convert(date,Dateadd(day,-1,@UltimaData))
					 end;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

--- | Acordos informações complementares

If Object_id('Tempdb..#AcordosInformacoesComplementares') Is not null Drop table #AcordosInformacoesComplementares;
Create table #AcordosInformacoesComplementares (
	IdAcordo int,
	DataEnvioProposta smalldatetime,
	ValorContraProposta money,
	PlanoContraProposta tinyint,
	DataVencimentoContraProposta date,
	DataRetorno smalldatetime,
	IdCampanhaCodigoBarra bigint,
	IdBoleto int,
	IdJornada varchar(24),
	IdSimulacao varchar(24),
	IdCondicaoGeral varchar(24),
	IdResumo varchar(24),
	CodigoAlcada smallint,
	CodigoBanco varchar(4),
	NumeroAgencia varchar(5),
	NumeroConta varchar(20)
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

/* Insere novos acordos */

With AcordosCTE as (
	Select
		IdAcordo
	From misitau.cob.Acordos b
	Where
		DataInclusao >= @UltimaData
		or DataCancelamento >= @UltimaData
		or DataAprovacaoProposta >= @UltimaData

	union all

	Select
		IdAcordo
	From misitau.cob.AcordosParcelasPagar b
	Where
		b.DataPagamento = @DataPagamento
		or b.DataVencimento between @UltimaData and Convert(date,Dateadd(hour,-3,Getdate()))
) 
Insert into #AcordosInformacoesComplementares (
												IdAcordo,
												DataEnvioProposta,
												ValorContraProposta,
												PlanoContraProposta,
												DataVencimentoContraProposta,
												DataRetorno,
												IdCampanhaCodigoBarra,
												IdBoleto,
												IdJornada,
												IdSimulacao,
												IdCondicaoGeral,
												IdResumo,
												CodigoAlcada,
												CodigoBanco,
												NumeroAgencia,
												NumeroConta
											)
Select
	IdAcordo,
	DataEnvioProposta,
	ValorContraProposta,
	PlanoContraProposta,
	DataVencimentoContraProposta,
	DataRetorno,
	IdCampanhaCodigoBarra,
	IdBoleto,
	IdJornada,
	IdSimulacao,
	IdCondicaoGeral,
	IdResumo,
	CodigoAlcada,
	CodigoBanco,
	NumeroAgencia,
	NumeroConta
From misitau.cli.AcordosInformacoesComplementares a
Where
	Exists (Select 1
			From AcordosCTE b
			Where
				a.IdAcordo = b.IdAcordo)
	
Set @LinhasOrigem = @@RowCount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgTitulosInformacoesComplementares on #AcordosInformacoesComplementares (IdAcordo);

------------------------------> Tratamento de orfaos (FK)

Set @Etapa = 'Tratamento de orfaos';

/* Registros cujo pai ainda não está no destino ficam para a próxima execução (watermark recua até eles) */
Select 
    @IdOrfaoMin = Min(s.IdAcordo)
From #AcordosInformacoesComplementares s
Where
    (s.IdAcordo is not null 
    and Not exists (Select 1 
                    From dbo.Acordos p 
                    Where 
                        p.IdAcordo = s.IdAcordo));

If @IdOrfaoMin is not null
Begin
    Delete s
    From #AcordosInformacoesComplementares s
    Where
        (s.IdAcordo is not null 
        and Not exists (Select 1 
                        From dbo.Acordos p 
                        Where 
                            p.IdAcordo = s.IdAcordo));

    Set @LinhasDescartadas = @@Rowcount;
End;

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdAcordo) 
From #AcordosInformacoesComplementares;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Set @NovaUltimaData = @UltimaData;

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update a
Set a.DataEnvioProposta = b.DataEnvioProposta,
	a.ValorContraProposta = b.ValorContraProposta,
	a.PlanoContraProposta = b.PlanoContraProposta,
	a.DataVencimentoContraProposta = b.DataVencimentoContraProposta,
	a.DataRetorno = b.DataRetorno,
	a.IdCampanhaCodigoBarra = b.IdCampanhaCodigoBarra,
	a.IdBoleto = b.IdBoleto,
	a.IdJornada = b.IdJornada,
	a.IdSimulacao = b.IdSimulacao,
	a.IdCondicaoGeral = b.IdCondicaoGeral,
	a.IdResumo = b.IdResumo,
	a.CodigoAlcada = b.CodigoAlcada,
	a.CodigoBanco = b.CodigoBanco,
	a.NumeroAgencia = b.NumeroAgencia,
	a.NumeroConta = b.NumeroConta
From misitau.dbo.AcordosInformacoesComplementares a
Inner join #AcordosInformacoesComplementares b on a.IdAcordo = b.IdAcordo
Where
    Exists (Select a.DataEnvioProposta, a.ValorContraProposta, a.PlanoContraProposta, a.DataVencimentoContraProposta, a.DataRetorno, a.IdCampanhaCodigoBarra,
				   a.IdBoleto, a.IdJornada, a.IdSimulacao, a.IdCondicaoGeral, a.IdResumo, a.CodigoAlcada, a.CodigoBanco, a.NumeroAgencia, a.NumeroConta
            Except
            Select b.DataEnvioProposta, b.ValorContraProposta, b.PlanoContraProposta, b.DataVencimentoContraProposta, b.DataRetorno, b.IdCampanhaCodigoBarra,
				   b.IdBoleto, b.IdJornada, b.IdSimulacao, b.IdCondicaoGeral, b.IdResumo, b.CodigoAlcada, b.CodigoBanco, b.NumeroAgencia, b.NumeroConta);

Set @LinhasAtualizadas = @@Rowcount;

--- | Tabela fisica

Insert into misitau.dbo.AcordosInformacoesComplementares (
														 IdAcordo,
														 DataEnvioProposta,
														 ValorContraProposta,
														 PlanoContraProposta,
														 DataVencimentoContraProposta,
														 DataRetorno,
														 IdCampanhaCodigoBarra,
														 IdBoleto,
														 IdJornada,
														 IdSimulacao,
														 IdCondicaoGeral,
														 IdResumo,
														 CodigoAlcada,
														 CodigoBanco,
														 NumeroAgencia,
														 NumeroConta
														)
Select distinct
	IdAcordo,
	DataEnvioProposta,
	ValorContraProposta,
	PlanoContraProposta,
	DataVencimentoContraProposta,
	DataRetorno,
	IdCampanhaCodigoBarra,
	IdBoleto,
	IdJornada,
	IdSimulacao,
	IdCondicaoGeral,
	IdResumo,
	CodigoAlcada,
	CodigoBanco,
	NumeroAgencia,
	NumeroConta
From #AcordosInformacoesComplementares a With(nolock)
Where
	Not exists (Select 1
				From misitau.dbo.AcordosInformacoesComplementares b With(nolock)
				Where
					a.IdAcordo = b.IdAcordo);

Set @LinhasInseridas = @@RowCount;

--- | Atualiza controle de carga na mesma transação (dado e watermark andam juntos)

Update etl.ControleCarga
Set UltimoId = Case 
                when @NovoUltimoId > @UltimoId then @NovoUltimoId 
                else @UltimoId 
               end,
    UltimaDataAtualizacao = Case 
                                when @NovaUltimaData > Isnull(UltimaDataAtualizacao, '19000101') then @NovaUltimaData 
                                else UltimaDataAtualizacao 
                            end,
    DataUltimaCarga = log.FnDataHoraAtual(),
    IdUltimaExecucao = @IdExecucao
Where
    NomeTabela = @NomeTabela;

Commit Transaction;

------------------------------> Controles de log

Set @Etapa = 'Controles de log';

/* Grava volumetria controles de log */
Exec log.ProcControles
    @TipoLog = 'Volumetria',
    @IdExecucao = @IdExecucao,
    @NomeTabelaOrigem = 'cli.AcordosInformacoesComplementares',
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

    /* Propaga o erro: o Job/orquestrador precisa saber que falhou */
    Throw;

End Catch;
