/****** Object:  StoredProcedure [dbo].[ProcAcordosParcelasPagar]    Script Date: 14/12/2026 11:56:03 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
ALTER Procedure [dbo].[ProcAcordosParcelasPagar] 
     @DataReprocessamento datetime2(3) = null  /* opcional: força releitura a partir desta data */
as 

------------------------------> Descrição da procedure

/*
    Padrão de escrita: PascalCase
    Nome: ProcAcordosParcelasPagar
    DataCriação: 27/07/2026
    Criado por: João Henrique Cavalheiro Grillo
    DataAtualização:30/07/2026
    Atualizado por:

    Descrição atualização: (Data, Atualizado por, Descrição, git)

	30/07/2026 Leonardo Matheus Talarico: Foi alterado a forma que captura dados, agora se baseia nas datas da penultima execução da dbo.Acordos para seguir a mesma regra
	consultando diretamente na origem, agora a procedure é mais escalavel.
*/

------------------------------> Definições de variaveis e controles de ambiente

Set Nocount On;
Set Xact_Abort On;

Declare @NomeProcedure varchar(128) = Object_name(@@Procid),
        @NomeTabela varchar(128) = 'dbo.AcordosParcelasPagar',
        @Etapa varchar(100) = 'Inicio',
        @IdExecucao int,
        @Agora datetime2(3) = log.FnDataHoraAtual(),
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
If Not exists (Select 1 From dbo.AcordosParcelasPagar)
Begin
    Set @UltimoId = 0;
    Set @UltimaData = Coalesce(@DataReprocessamento, @DataInicioCarga);
End;

------------------------------> Criacao de tabelas temporarias

Set @Etapa = 'Criacao das tabelas temporarias';

Drop table if exists #AcordosParcelasPagar;
Create table #AcordosParcelasPagar (
    IdAcordoParcelaPagar int,
    IdAcordo int,
    NumeroParcela tinyint,
    DataVencimento date,
    Valor money,
    DataPagamento date,
    ValorPago money
);

------------------------------> Carga das tabelas temporarias

Set @Etapa = 'Carga das tabelas temporarias';

/* Cópia do dia: só os acordos que estão em dbo.Acordos (carregada antes, na mesma execução).
   Relê todas as linhas desses acordos a cada ciclo; o upsert só grava o que mudou. */
Drop table if exists #IdsAcordos;
Create table #IdsAcordos (IdAcordo int not null);

Insert into #IdsAcordos With(Tablock) (IdAcordo)
Select Distinct
    a.IdAcordo
From dbo.Acordos a;

Create unique clustered index CxIdsAcordos on #IdsAcordos (IdAcordo);

--- | Linhas dos acordos do dia
Insert into #AcordosParcelasPagar With(Tablock) (
                                                IdAcordoParcelaPagar,
                                                IdAcordo,
                                                NumeroParcela,
                                                DataVencimento,
                                                Valor,
                                                DataPagamento,
                                                ValorPago
                                               )
Select
    a.IdAcordoParcelaPagar,
    a.IdAcordo,
    a.NumeroParcela,
    a.DataVencimento,
    a.Valor,
    a.DataPagamento,
    a.ValorPago
From cob.AcordosParcelasPagar a
Where
    Exists (Select 1 
            From #IdsAcordos i 
            Where 
                i.IdAcordo = a.IdAcordo);

Set @LinhasOrigem += @@Rowcount;

------------------------------> Criacao de índices

Set @Etapa = 'Criacao de indices';

/* Clusterizado único na chave: acelera o upsert e acusa chave duplicada na origem */
Create unique clustered index CxStgAcordosParcelasPagar on #AcordosParcelasPagar (IdAcordoParcelaPagar);

--- | Calcula watermarks (a partir dos dados lidos, não do relógio)

Select 
    @NovoUltimoId = Max(IdAcordoParcelaPagar) 
From #AcordosParcelasPagar;

If @IdOrfaoMin is not null and @IdOrfaoMin - 1 < Isnull(@NovoUltimoId, @IdOrfaoMin)
    Set @NovoUltimoId = @IdOrfaoMin - 1;

Select 
    @NovaUltimaData = Max(DataPagamento)
From #AcordosParcelasPagar
Where
    DataPagamento <= Dateadd(day, 1, @Agora); /* ignora datas futuras inválidas */

------------------------------> Persistencia final

Set @Etapa = 'Persistencia final';

Begin Transaction;

--- | Atualiza somente registros que realmente mudaram (Except trata Null corretamente)

Update d
Set d.IdAcordo = s.IdAcordo,
    d.NumeroParcela = s.NumeroParcela,
    d.DataVencimento = s.DataVencimento,
    d.Valor = s.Valor,
    d.DataPagamento = s.DataPagamento,
    d.ValorPago = s.ValorPago
From dbo.AcordosParcelasPagar d
Inner join #AcordosParcelasPagar s on s.IdAcordoParcelaPagar = d.IdAcordoParcelaPagar
Where
    Exists (Select s.IdAcordo, s.NumeroParcela, s.DataVencimento, s.Valor, s.DataPagamento, s.ValorPago
            Except
            Select d.IdAcordo, d.NumeroParcela, d.DataVencimento, d.Valor, d.DataPagamento, d.ValorPago);

Set @LinhasAtualizadas = @@Rowcount;

--- | Insere registros novos

Insert into dbo.AcordosParcelasPagar (
                                        IdAcordoParcelaPagar,
                                        IdAcordo,
                                        NumeroParcela,
                                        DataVencimento,
                                        Valor,
                                        DataPagamento,
                                        ValorPago
                                    )
Select
    s.IdAcordoParcelaPagar,
    s.IdAcordo,
    s.NumeroParcela,
    s.DataVencimento,
    s.Valor,
    s.DataPagamento,
    s.ValorPago
From #AcordosParcelasPagar s
Where
    Not exists (Select 1 
                From dbo.AcordosParcelasPagar d 
                Where 
                    d.IdAcordoParcelaPagar = s.IdAcordoParcelaPagar);

Set @LinhasInseridas = @@Rowcount;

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
    @NomeTabelaOrigem = 'cob.AcordosParcelasPagar',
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
